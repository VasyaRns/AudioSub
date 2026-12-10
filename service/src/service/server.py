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

import numpy as np
from websockets.asyncio.server import ServerConnection, serve
from websockets.exceptions import ConnectionClosed
from websockets.http11 import Request, Response

from service.errors import ServiceError
from service.index import Journal
from service.settings import apply_glossary
from service.vad import SAMPLE_RATE, Phrase, Probability, Segmenter
from service.words import TimedRecognize, cut_window, split_long

HOST = "127.0.0.1"
PAUSE_MS = 400
# Порог transcribe() из карточки ai-sage/GigaAM-v3 (LONGFORM_THRESHOLD): длиннее модель не обещает.
DEFAULT_MAX_PHRASE_S = 25.0
# 30 мс PCM — 960 байт; запас на случай, если клиент склеит несколько кадров.
MAX_MESSAGE_BYTES = 64 * 1024
# Клиент шлёт это текстовым кадром вместо закрытия: сервер дораспознаёт хвост, отправит его и закроет сам.
END_MESSAGE = "end"
# Фраза до 25 с float32 — до 1,6 МБ. Полная очередь перестаёт читать сокет, и потери видны клиенту, а не растёт память.
MAX_QUEUED_PHRASES = 8

Recognize = Callable[[np.ndarray], str]


@dataclass
class Pending:
    start: float
    end: float
    closed: float
    samples: np.ndarray | None = None
    text: str | None = None


def _pending(phrase: Phrase, closed: float) -> Pending:
    return Pending(phrase.start, phrase.end, closed, samples=phrase.samples)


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
) -> None:
    http_server = None
    http_task = None
    if http_port is not None:
        if journal is None:
            raise ServiceError("server_failed", "HTTP запущен без индекса")
        http_server, http_task = await _start_http(http_port, journal, token, offline, settings)

    async def handler(connection: ServerConnection) -> None:
        current = settings.load() if settings is not None else None
        if current is None:
            segmenter = Segmenter(make_vad(), pause_ms=PAUSE_MS, max_phrase_s=max_phrase_s)
            defer = False
            file_format = "md"
        else:
            segmenter = Segmenter(
                make_vad(),
                pause_ms=PAUSE_MS,
                max_phrase_s=max_phrase_s,
                threshold=current["vad_threshold"],
            )
            defer = current["pause_on_silence"]
            file_format = current["format"]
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


async def _start_http(port: int, journal: Journal, token: str | None, offline: bool = False, settings=None):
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
            create_app(journal, token, offline=offline, settings=settings),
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
) -> None:
    # None — конец потока: отправитель дорабатывает очередь и выходит.
    phrases: asyncio.Queue[Pending | None] = asyncio.Queue(maxsize=MAX_QUEUED_PHRASES)
    session_id = None
    if journal is not None:
        session_id = await asyncio.to_thread(
            lambda: journal.begin_session(defer=defer, file_format=file_format)
        )
    sender = asyncio.create_task(
        _send_transcripts(
            connection, phrases, recognize, journal, session_id, timed, max_samples, settings
        )
    )
    split_task: asyncio.Task[None] | None = None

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
            await phrases.put(Pending(bounds[0], bounds[1], closed, text=text))

        split_task = asyncio.create_task(run_split())

    try:
        while True:
            try:
                async with asyncio.timeout(PAUSE_MS / 1000):
                    message = await connection.recv()
            except TimeoutError:
                # Клиент замолчал посреди фразы: пауза в потоке не придёт, закрываем по часам.
                if (phrase := segmenter.flush()) is not None:
                    await phrases.put(_pending(phrase, time.monotonic()))
                continue
            except ConnectionClosed:
                return
            if isinstance(message, str):
                if message == END_MESSAGE:
                    # Сначала забираем хвост. Окно, которое ещё считается, увидит новое поколение и не отрежет его.
                    phrase = segmenter.flush()
                    if phrase is not None:
                        await phrases.put(_pending(phrase, time.monotonic()))
                    await phrases.put(None)
                    await sender
                    return
                print("Текстовый кадр пропущен: ждём PCM s16le или end", file=sys.stderr)
                continue
            if journal is not None:
                journal.note_audio(message)
            for phrase in segmenter.feed(message):
                await phrases.put(_pending(phrase, time.monotonic()))
            await consider_split()
    finally:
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
        Pending(item.start + start / SAMPLE_RATE, item.start + end / SAMPLE_RATE, item.closed, text=text)
        for start, end, text in pieces
    ]


async def _send_transcripts(
    connection: ServerConnection,
    phrases: asyncio.Queue[Pending | None],
    recognize: Recognize,
    journal: Journal | None,
    session_id: str | None,
    timed: TimedRecognize | None,
    max_samples: int,
    settings=None,
) -> None:
    next_id = 1
    while True:
        item = await phrases.get()
        if item is None:
            return
        for part in await _expand(item, timed, max_samples):
            text = part.text
            if text is None:
                if part.samples is None:
                    continue
                try:
                    text = await asyncio.to_thread(recognize, part.samples)
                except Exception:
                    traceback.print_exc(file=sys.stderr)
                    continue
                text = text.strip()
            if settings is not None:
                text = apply_glossary(text, settings.load()["glossary"])
            if not text:
                continue
            if journal is not None and session_id is not None:
                latency_ms = max(0, int(round((time.monotonic() - part.closed) * 1000)))
                await asyncio.to_thread(
                    journal.append_phrase, session_id, part.start, part.end, text, latency_ms
                )
            payload = {"id": next_id, "start": round(part.start, 3), "end": round(part.end, 3), "text": text}
            try:
                await connection.send(json.dumps(payload, ensure_ascii=False))
            except ConnectionClosed:
                return
            next_id += 1
