import asyncio
import hmac
import http
import json
import os
import socket
import sys
import time
import traceback
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import numpy as np
from websockets.asyncio.server import ServerConnection, serve
from websockets.exceptions import ConnectionClosed
from websockets.http11 import Request, Response

from service.errors import ServiceError
from service.filters import (
    is_cyrillic_crumb,
    is_kept_acknowledgement,
    is_latin_noise,
    is_short_final,
    strip_mixed_latin,
)
from service.freshness import final as note_final
from service.freshness import partial as note_partial
from service.freshness import skip as note_skip
from service.freshness import tick as note_open
from service.gate import GATE, CancelledInference, partial_run
from service.hypothesis import StablePrefix, step_ms, stitch
from service.index import Journal
from service.polish import continue_phrase, polish
from service.settings import apply_glossary
from service.vad import SAMPLE_RATE, Phrase, Probability, Segmenter
from service.words import TimedRecognize, Word, cut_window, sentence_spans, split_long, words_before_last

HOST = "127.0.0.1"
# Тишина до финала. Раньше 400 мс, и строка появлялась только когда фраза уже кончилась.
# 250 мс — около восьми шагов Silero (32 мс). Короче пауза легко режет фразу на вдохе.
PAUSE_MS = 250
# Пока речь идёт, гипотеза считается не чаще чем раз в 500 мс нового звука
# и только если предыдущий проход уже закончился: вторая в очередь не встаёт.
# Считается хвост 6–8 с, уже подтверждённый префикс в модель не входит.
PARTIAL_INTERVAL_MS = 500
# GigaAM обещает до 25 с. Режем на 12: без паузы одна строка собирает нескольких людей.
# --max-phrase перекрывает. Приложение этот флаг не передаёт.
DEFAULT_MAX_PHRASE_S = 12.0
# 30 мс PCM — 960 байт; запас на случай, если клиент склеит несколько кадров.
MAX_MESSAGE_BYTES = 64 * 1024
# Клиент шлёт это текстовым кадром вместо закрытия: сервер дораспознаёт хвост, отправит его и закроет сам.
END_MESSAGE = "end"
# Фраза до 12 с float32 — около 0,8 МБ. Полная очередь перестаёт читать сокет, и потери видны клиенту, а не растёт память.
MAX_QUEUED_PHRASES = 8

Recognize = Callable[[np.ndarray], str]


def _glossary_keep(document) -> tuple[str, ...]:
    if not document:
        return ()
    return tuple(
        rule["to"]
        for rule in document.get("glossary") or ()
        if isinstance(rule, dict) and isinstance(rule.get("to"), str) and rule["to"].strip()
    )


@dataclass
class Pending:
    start: float
    end: float
    closed: float
    samples: np.ndarray | None = None
    text: str | None = None
    partial: bool = False
    # Конец звука, вошедшего в гипотезу, длина фразы и сколько считалась модель.
    captured: float | None = None
    phrase_s: float | None = None
    compute_s: float | None = None
    # Продолжение уже выпущенного куска: на стыке снимается повтор.
    continues: bool = False
    words: tuple[Word, ...] | None = None


def _pending(phrase: Phrase, closed: float) -> Pending:
    return Pending(phrase.start, phrase.end, closed, samples=phrase.samples)


def channel_from_path(path: str) -> str:
    query = parse_qs(urlparse(path).query)
    values = query.get("source", [])
    if values and values[0] == "mic":
        return "mic"
    return "sys"


def _debug_wav(source: str = "sys"):
    """AUDIOSUB_DEBUG_WAV — путь WAV. Нет переменной, ничего не пишем."""

    path = os.environ.get("AUDIOSUB_DEBUG_WAV")
    if not path:
        return None
    if source == "mic":
        root, ext = os.path.splitext(path)
        path = f"{root}-mic{ext}"
    import wave

    handle = wave.open(path, "wb")
    handle.setnchannels(1)
    handle.setsampwidth(2)
    handle.setframerate(SAMPLE_RATE)
    return handle


def vad_path() -> Path:
    override = os.environ.get("AUDIOSUB_VAD")
    if override:
        return Path(override).expanduser()
    return Path.home() / "Library" / "Application Support" / "AudioSub" / "silero_vad.onnx"


async def run(
    port: int,
    recognize: Recognize,
    make_vad: Callable[[], Probability],
    *,
    max_phrase_s: float = DEFAULT_MAX_PHRASE_S,
    on_ready: Callable[[int], None] = lambda port: None,
    exit_with_stdin: bool = False,
    token: str | None = None,
    journal: Journal | None = None,
    http_port: int | None = None,
    timed: TimedRecognize | None = None,
    offline: bool = False,
    settings=None,
    debug: bool = False,
) -> None:
    http_server = None
    http_task = None
    if http_port is not None:
        if journal is None:
            raise ServiceError("server_failed", "HTTP запущен без индекса")
        http_server, http_task = await _start_http(http_port, journal, token, offline, settings, debug)

    async def handler(connection: ServerConnection) -> None:
        current = settings.load() if settings is not None else None
        if current is None:
            pause_ms = PAUSE_MS
            partial_ms = PARTIAL_INTERVAL_MS
            segmenter = Segmenter(make_vad(), pause_ms=pause_ms, max_phrase_s=max_phrase_s)
            defer = False
            file_format = "md"
        else:
            pause_ms = int(current["pause_ms"])
            partial_ms = int(current["partial_interval_ms"])
            segmenter = Segmenter(
                make_vad(),
                pause_ms=pause_ms,
                max_phrase_s=max_phrase_s,
                threshold=current["vad_threshold"],
            )
            defer = current["pause_on_silence"]
            file_format = current["format"]
        source = channel_from_path(connection.request.path if connection.request else "/")
        await _serve_connection(
            connection,
            segmenter,
            recognize,
            journal,
            timed,
            int(max_phrase_s * SAMPLE_RATE),
            defer=defer,
            file_format=file_format,
            settings=settings,
            pause_ms=pause_ms,
            partial_interval_ms=partial_ms,
            source=source,
        )

    def authorize(connection: ServerConnection, request: Request) -> Response | None:
        if token is None:
            return None
        given = request.headers.get("Authorization", "")
        if hmac.compare_digest(given.encode(), f"Bearer {token}".encode()):
            return None
        return connection.respond(http.HTTPStatus.UNAUTHORIZED, "Неверный токен\n")

    try:
        async with serve(
            handler, HOST, port, max_size=MAX_MESSAGE_BYTES, compression=None, process_request=authorize
        ) as server:
            on_ready(server.sockets[0].getsockname()[1])
            if exit_with_stdin:
                # Приложение держит stdin открытым; EOF значит, что родитель умер и сервер не нужен.
                await asyncio.to_thread(sys.stdin.buffer.read)
                return
            await server.serve_forever()
    finally:
        if http_server is not None:
            http_server.should_exit = True
            await http_task


async def _start_http(
    port: int, journal: Journal, token: str | None, offline: bool = False, settings=None, debug: bool = False
):
    import uvicorn

    from service.api import create_app

    # Свой сокет, а не bind внутри uvicorn: тот при занятом порте вызывает sys.exit.
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.bind((HOST, port))
        sock.listen(128)
        sock.setblocking(False)
    except OSError as error:
        sock.close()
        raise ServiceError("server_failed", f"HTTP не запустился: {error}") from error
    server = uvicorn.Server(
        uvicorn.Config(
            create_app(journal, token, offline=offline, settings=settings, debug=debug),
            log_level="warning",
            access_log=False,
        )
    )
    task = asyncio.create_task(server.serve(sockets=[sock]))
    for _ in range(100):
        if server.started or task.done():
            break
        await asyncio.sleep(0.02)
    if task.done():
        error = task.exception()
        if error is not None:
            raise ServiceError("server_failed", f"HTTP не запустился: {error}") from error
    if not server.started:
        server.should_exit = True
        await task
        raise ServiceError("server_failed", "HTTP не запустился")
    return server, task


async def _serve_connection(
    connection: ServerConnection,
    segmenter: Segmenter,
    recognize: Recognize,
    journal: Journal | None,
    timed: TimedRecognize | None,
    max_samples: int,
    *,
    defer: bool = False,
    file_format: str = "md",
    settings=None,
    pause_ms: int = PAUSE_MS,
    partial_interval_ms: int = PARTIAL_INTERVAL_MS,
    source: str = "sys",
) -> None:
    # None — конец потока: отправитель дорабатывает очередь и выходит.
    phrases: asyncio.Queue[Pending | None] = asyncio.Queue(maxsize=MAX_QUEUED_PHRASES)
    session_id = None
    if journal is not None:
        def open_session() -> str:
            live = journal.live_session_id()
            if live is not None:
                return journal.attach_session(live)
            return journal.begin_session(defer=defer, file_format=file_format)

        session_id = await asyncio.to_thread(open_session)
    sender = asyncio.create_task(
        _send_transcripts(
            connection, phrases, recognize, journal, session_id, timed, max_samples, settings, source
        )
    )
    # Только замер: сырой PCM сессии, чтобы финал сверить с полным recognize.
    debug_wav = _debug_wav(source)
    split_task: asyncio.Task[None] | None = None
    partial_task: asyncio.Task[None] | None = None
    # Финал увеличивает эпоху: гипотеза, посчитанная по уже закрытой фразе, в сокет не попадает.
    epoch = 0
    last_partial_n = 0
    last_generation = -1
    prefix = StablePrefix()
    hypothesis_ms = step_ms(partial_interval_ms)
    # Открытая фраза продолжает кусок, который уже ушёл после принудительной резки.
    carry = False

    async def emit_final(item: Pending, cut: bool = False) -> None:
        nonlocal epoch, last_partial_n, carry
        item.continues = carry
        carry = cut
        epoch += 1
        last_partial_n = 0
        prefix.reset()
        # Обрывает session.run гипотезы, чтобы финал не делил с ней сессию.
        GATE.request_cancel()
        if partial_task is not None and not partial_task.done():
            partial_task.cancel()
        await phrases.put(item)

    async def consider_partial() -> None:
        nonlocal partial_task, last_partial_n, last_generation
        if hypothesis_ms <= 0:
            return
        step = int(hypothesis_ms * SAMPLE_RATE / 1000)
        span = segmenter.open_span()
        if partial_task is not None and not partial_task.done():
            if span is not None and span[2] - last_partial_n >= step:
                note_skip()
            return
        if span is None:
            return
        generation, start, count = span
        if generation != last_generation:
            last_generation = generation
            last_partial_n = 0
            prefix.reset()
        if count < step or count - last_partial_n < step:
            return
        last_partial_n = count
        origin = prefix.plan(count)
        if origin >= count:
            return
        samples = segmenter.copy_from(origin)
        if len(samples) == 0:
            return
        seen = epoch
        captured = time.monotonic()
        phrase_s = count / SAMPLE_RATE
        prefix_text = prefix.text
        tail_origin = origin

        async def run_partial() -> None:
            continues = carry
            started = time.perf_counter()
            words: tuple = ()
            # to_thread копирует контекст, поэтому флаг виден внутри session.run гипотезы.
            token = partial_run.set(True)
            try:
                if timed is not None:
                    recognized = await asyncio.to_thread(timed, samples)
                    text = recognized.text if isinstance(recognized.text, str) else ""
                    words = tuple(recognized.words)
                else:
                    text = await asyncio.to_thread(recognize, samples)
            except CancelledInference:
                return
            except Exception:
                if seen != epoch:
                    return
                traceback.print_exc(file=sys.stderr)
                return
            finally:
                partial_run.reset(token)
            compute_s = time.perf_counter() - started
            if seen != epoch or not isinstance(text, str):
                return
            prefix.remember(tail_origin, words)
            text = stitch(prefix_text, text).strip()
            if not text:
                return
            try:
                phrases.put_nowait(
                    Pending(
                        start,
                        start + count / SAMPLE_RATE,
                        time.monotonic(),
                        text=text,
                        partial=True,
                        continues=continues,
                        captured=captured,
                        phrase_s=phrase_s,
                        compute_s=compute_s,
                    )
                )
            except asyncio.QueueFull:
                return

        partial_task = asyncio.create_task(run_partial())

    async def consider_split() -> None:
        nonlocal split_task
        if timed is None or (split_task is not None and not split_task.done()):
            return
        snap = segmenter.overlong()
        if snap is None:
            return
        generation, window = snap
        closed = time.monotonic()

        async def run_split() -> None:
            try:
                recognized = await asyncio.to_thread(timed, window)
            except Exception:
                traceback.print_exc(file=sys.stderr)
                segmenter.block_split(generation)
                return
            cut = cut_window(recognized, keep_last=False)
            if cut is None or cut[1] is None or cut[1] <= 0 or cut[1] >= len(window):
                segmenter.block_split(generation)
                return
            text, count = cut
            bounds = segmenter.commit(generation, count)
            if bounds is None:
                return
            await emit_final(
                Pending(
                    bounds[0],
                    bounds[1],
                    closed,
                    text=text,
                    words=words_before_last(recognized),
                ),
                cut=True,
            )

        split_task = asyncio.create_task(run_split())

    try:
        while True:
            try:
                async with asyncio.timeout(pause_ms / 1000):
                    message = await connection.recv()
            except TimeoutError:
                # Клиент замолчал посреди фразы: пауза в потоке не придёт, закрываем по часам.
                if (phrase := segmenter.flush()) is not None:
                    await emit_final(_pending(phrase, time.monotonic()))
                continue
            except ConnectionClosed:
                return
            if isinstance(message, str):
                if message == END_MESSAGE:
                    # Сначала забираем хвост. Окно, которое ещё считается, увидит новое поколение и не отрежет его.
                    phrase = segmenter.flush()
                    if phrase is not None:
                        await emit_final(_pending(phrase, time.monotonic()))
                    await phrases.put(None)
                    await sender
                    return
                print("Текстовый кадр пропущен: ждём PCM s16le или end", file=sys.stderr)
                continue
            if journal is not None:
                journal.note_audio(message)
            if debug_wav is not None:
                debug_wav.writeframes(message)
            for phrase in segmenter.feed(message):
                await emit_final(_pending(phrase, time.monotonic()))
            span = segmenter.open_span()
            note_open(None if span is None else span[2] / SAMPLE_RATE)
            await consider_partial()
            await consider_split()
    finally:
        if debug_wav is not None:
            debug_wav.close()
        if partial_task is not None and not partial_task.done():
            partial_task.cancel()
        if split_task is not None and not split_task.done():
            split_task.cancel()
        if not sender.done():
            sender.cancel()
            try:
                await sender
            except asyncio.CancelledError:
                pass
        if journal is not None and session_id is not None:
            await asyncio.to_thread(journal.end_session, session_id)


async def _expand(item: Pending, timed: TimedRecognize | None, max_samples: int) -> list[Pending]:
    if item.text is not None or item.samples is None or timed is None or len(item.samples) <= max_samples:
        return [item]
    pieces = await asyncio.to_thread(split_long, item.samples, timed, max_samples)
    return [
        Pending(
            item.start + start / SAMPLE_RATE,
            item.start + end / SAMPLE_RATE,
            item.closed,
            text=text,
            words=words,
            continues=item.continues if index == 0 else True,
        )
        for index, (start, end, text, words) in enumerate(pieces)
    ]


def _lines(
    part: Pending,
    text: str | None,
    words: tuple[Word, ...] | None,
) -> list[tuple[str, float, float, float, float]]:
    """Текст, время строки, конец в файле, начало и конец для порога 0,4 с.

    Одно предложение на всю фразу мерится звуком фразы. Несколько — от слова до слова.
    Гипотеза остаётся одной строкой.
    """

    if part.partial or not words:
        if not text:
            return []
        return [(text, part.start, part.end, part.start, part.end)]
    spans = sentence_spans(words)
    if not spans:
        if not text:
            return []
        return [(text, part.start, part.end, part.start, part.end)]
    duration = max(0.0, part.end - part.start)
    sole = len(spans) == 1
    lines: list[tuple[str, float, float, float, float]] = []
    for index, (piece, rel_start, _rel_end) in enumerate(spans):
        rel_start = min(max(rel_start, 0.0), duration)
        clock = part.start + rel_start
        if sole:
            lines.append((piece, clock, part.end, part.start, part.end))
            continue
        if index + 1 < len(spans):
            nxt = min(max(spans[index + 1][1], rel_start), duration)
            end = part.start + nxt
        else:
            end = part.end
        if end < clock:
            end = clock
        lines.append((piece, clock, end, clock, end))
    return lines


async def _send_transcripts(
    connection: ServerConnection,
    phrases: asyncio.Queue[Pending | None],
    recognize: Recognize,
    journal: Journal | None,
    session_id: str | None,
    timed: TimedRecognize | None,
    max_samples: int,
    settings=None,
    source: str = "sys",
) -> None:
    next_id = 1
    draft_shown = False
    last_final = ""
    while True:
        item = await phrases.get()
        if item is None:
            return
        try:
            parts = await _expand(item, timed, max_samples)
        except Exception:
            traceback.print_exc(file=sys.stderr)
            # Исключение из разрезки роняло отправителя и всю сессию. Фраза идёт одним recognize.
            parts = [item]
        for part in parts:
            text = part.text
            words = part.words
            if text is None and part.samples is not None:
                # Гипотеза, которую финал оборвал, должна отпустить сессию до полного прохода.
                await asyncio.to_thread(GATE.wait_idle)
                try:
                    if timed is not None and not part.partial:
                        recognized = await asyncio.to_thread(timed, part.samples)
                        raw = recognized.text if isinstance(recognized.text, str) else ""
                        text = raw.strip()
                        words = tuple(recognized.words)
                    else:
                        raw = await asyncio.to_thread(recognize, part.samples)
                        text = raw.strip() if isinstance(raw, str) else ""
                except CancelledInference:
                    text = None
                except Exception:
                    traceback.print_exc(file=sys.stderr)
                    text = None
            document = settings.load() if settings is not None else None
            drop_short = True if document is None else bool(document.get("drop_short_phrases", True))
            lines = _lines(part, text, words)
            # Повтор снимается только у первого оставшегося предложения продолжения.
            continued = part.continues
            sent = False
            for piece, clock, file_end, short_start, short_end in lines:
                text = piece
                if text:
                    text = polish(text)
                if text and document is not None:
                    text = apply_glossary(text, document["glossary"])
                if text and drop_short:
                    kept = _glossary_keep(document)
                    text = strip_mixed_latin(text, kept)
                    if text and (is_latin_noise(text, kept) or is_cyrillic_crumb(text)):
                        text = ""
                if text and last_final and continued:
                    text = continue_phrase(last_final, text)
                if not text:
                    continue
                continued = False
                sent = True
                draft_shown = part.partial
                # Гипотеза не пишется в файл: её сменит следующая или финал с тем же id.
                # Короткий финал уходит в сокет, но не в файл и базу: окно его ещё показывает.
                # Согласие из одного слова пишем и короче 0,4 с.
                too_short = (
                    drop_short
                    and is_short_final(text, short_start, short_end)
                    and not is_kept_acknowledgement(text)
                )
                persist = (
                    not part.partial
                    and journal is not None
                    and session_id is not None
                    and not too_short
                )
                if persist:
                    latency_ms = max(0, int(round((time.monotonic() - part.closed) * 1000)))
                    await asyncio.to_thread(
                        journal.append_phrase,
                        session_id,
                        clock,
                        file_end,
                        text,
                        latency_ms,
                        source=source,
                    )
                payload = {
                    "id": next_id,
                    "start": round(clock, 3),
                    "end": round(file_end, 3),
                    "text": text,
                    "source": source,
                }
                if part.partial:
                    payload["partial"] = True
                else:
                    last_final = text
                    next_id += 1
                try:
                    await connection.send(json.dumps(payload, ensure_ascii=False))
                except ConnectionClosed:
                    return
                if part.partial and part.captured is not None and part.phrase_s is not None and part.compute_s is not None:
                    note_partial(part.phrase_s, part.compute_s, time.monotonic() - part.captured)
                elif not part.partial:
                    note_final(max(0.0, file_end - clock), max(0.0, (time.monotonic() - part.closed) * 1000))
            if sent or part.partial:
                continue
            # Финал пустой, а гипотеза уже на экране: пустая гипотеза стирает черновую строку.
            if draft_shown:
                draft_shown = False
                payload = {
                    "id": next_id,
                    "start": round(part.start, 3),
                    "end": round(part.end, 3),
                    "text": "",
                    "partial": True,
                    "source": source,
                }
                try:
                    await connection.send(json.dumps(payload, ensure_ascii=False))
                except ConnectionClosed:
                    return
