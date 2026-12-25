import asyncio
import json
import threading
import time

import numpy as np
import pytest
from websockets.asyncio.client import connect
from websockets.exceptions import InvalidStatus

from service import server
from service.index import Journal
from service.settings import SettingsStore
from service.vad import SAMPLE_RATE, Segmenter
from service.words import TimedText, Word

FRAME_BYTES = 960  # 30 мс s16le 16 кГц


def loudness_vad(hop: np.ndarray) -> float:
    return 0.9 if np.abs(hop).max() > 0.05 else 0.0


def pcm(seconds: float, loud: bool) -> bytes:
    count = int(seconds * SAMPLE_RATE)
    return np.full(count, 8000 if loud else 0, dtype="<i2").tobytes()


def frames(data: bytes) -> list[bytes]:
    return [data[offset : offset + FRAME_BYTES] for offset in range(0, len(data), FRAME_BYTES)]


def feed_all(segmenter: Segmenter, data: bytes) -> list:
    phrases = []
    for frame in frames(data):
        phrases.extend(segmenter.feed(frame))
    return phrases


def test_default_phrase_cap_is_twelve_seconds():
    assert server.DEFAULT_MAX_PHRASE_S == 12
    assert Segmenter(loudness_vad)._max_phrase == 12 * SAMPLE_RATE


def test_queued_phrases_stay_at_eight():
    assert server.MAX_QUEUED_PHRASES == 8


def test_pause_closes_phrase_only_after_400ms():
    segmenter = Segmenter(loudness_vad)
    assert feed_all(segmenter, pcm(1.0, False) + pcm(1.0, True) + pcm(0.3, False)) == []
    phrases = feed_all(segmenter, pcm(0.2, False))
    assert len(phrases) == 1
    phrase = phrases[0]
    assert phrase.start == pytest.approx(0.9, abs=0.07)
    assert phrase.end == pytest.approx(2.1, abs=0.07)
    assert len(phrase.samples) == round((phrase.end - phrase.start) * SAMPLE_RATE)


def test_short_blip_is_dropped():
    segmenter = Segmenter(loudness_vad)
    assert feed_all(segmenter, pcm(0.1, True) + pcm(1.0, False)) == []


def test_long_speech_stays_open_until_pause():
    # Раньше лимит рубил фразу по сэмплу, посреди слова. Теперь она живёт до паузы VAD.
    segmenter = Segmenter(loudness_vad, max_phrase_s=2)
    assert feed_all(segmenter, pcm(5.0, True)) == []
    phrases = feed_all(segmenter, pcm(0.5, False))
    assert len(phrases) == 1
    assert phrases[0].end - phrases[0].start == pytest.approx(5.1, abs=0.08)


def test_flush_keeps_samples_past_last_hop():
    segmenter = Segmenter(loudness_vad)
    samples = int(1.02 * SAMPLE_RATE)
    assert feed_all(segmenter, pcm(samples / SAMPLE_RATE, True)) == []
    phrase = segmenter.flush()
    assert phrase is not None
    assert len(phrase.samples) == samples


def test_flush_keeps_phrase_shorter_than_minimum():
    # Остановка посреди короткого хвоста. Раньше порог 250 мс выбрасывал его целиком.
    segmenter = Segmenter(loudness_vad)
    samples = int(0.1 * SAMPLE_RATE)
    assert feed_all(segmenter, pcm(samples / SAMPLE_RATE, True)) == []
    phrase = segmenter.flush()
    assert phrase is not None
    assert len(phrase.samples) == samples


def test_commit_splits_only_at_requested_boundary_and_keeps_the_rest():
    segmenter = Segmenter(loudness_vad, max_phrase_s=2)
    assert feed_all(segmenter, pcm(2.5, True)) == []
    snap = segmenter.overlong()
    assert snap is not None
    generation, window = snap
    assert len(window) == int(2 * SAMPLE_RATE)
    cut = int(1.5 * SAMPLE_RATE)
    bounds = segmenter.commit(generation, cut)
    assert bounds == pytest.approx((0.0, 1.5), abs=0.04)
    assert segmenter.commit(generation, cut) is None
    phrase = segmenter.flush()
    assert phrase is not None
    assert len(phrase.samples) == pytest.approx(SAMPLE_RATE, abs=512)


def test_open_audio_copies_speech_and_leaves_the_phrase_open():
    segmenter = Segmenter(loudness_vad)
    assert segmenter.open_audio() is None
    assert feed_all(segmenter, pcm(0.1, True)) == []
    assert segmenter.open_audio() is None
    assert feed_all(segmenter, pcm(0.3, True)) == []
    snap = segmenter.open_audio()
    assert snap is not None
    _generation, start, audio = snap
    assert start == pytest.approx(0.0, abs=0.05)
    assert len(audio) == pytest.approx(0.4 * SAMPLE_RATE, abs=512)
    audio[0] = -1
    again = segmenter.open_audio()
    assert again is not None
    assert again[2][0] != -1
    assert feed_all(segmenter, pcm(0.1, True)) == []


def test_flush_closes_open_phrase():
    segmenter = Segmenter(loudness_vad)
    assert feed_all(segmenter, pcm(1.0, True)) == []
    phrase = segmenter.flush()
    assert phrase is not None
    assert phrase.end == pytest.approx(1.0, abs=0.07)
    assert segmenter.flush() is None


def test_unaligned_frames_keep_timeline():
    segmenter = Segmenter(loudness_vad)
    data = pcm(2.0, False) + pcm(1.0, True) + pcm(0.6, False)
    phrases = []
    for offset in range(0, len(data), 333):
        phrases.extend(segmenter.feed(data[offset : offset + 333]))
    assert len(phrases) == 1
    assert phrases[0].start == pytest.approx(1.9, abs=0.07)


def test_cpu_session_is_sequential_and_does_not_spin():
    import onnxruntime as rt

    from service.ort import cpu_session_options

    options = cpu_session_options(intra_op_threads=1)
    assert options.intra_op_num_threads == 1
    assert options.inter_op_num_threads == 1
    assert options.execution_mode == rt.ExecutionMode.ORT_SEQUENTIAL
    assert options.get_session_config_entry("session.intra_op.allow_spinning") == "0"
    spinning = cpu_session_options(intra_op_threads=2, spin_us=1000)
    assert spinning.get_session_config_entry("session.intra_op.allow_spinning") == "1"
    assert spinning.get_session_config_entry("session.intra_op.spin_duration_us") == "1000"


def test_vad_session_is_one_per_process():
    from pathlib import Path

    path = Path.home() / "Library/Application Support/AudioSub/silero_vad.onnx"
    if not path.is_file():
        pytest.skip("нет silero_vad.onnx")
    from service.vad import SileroVad

    first = SileroVad(path)
    second = SileroVad(path)
    assert first._runtime is second._runtime
    hop = np.zeros(512, dtype=np.float32)
    assert 0.0 <= first(hop) <= 1.0
    assert 0.0 <= second(hop) <= 1.0


def test_missing_vad_file(tmp_path):
    from service.errors import ServiceError
    from service.vad import SileroVad

    with pytest.raises(ServiceError) as error:
        SileroVad(tmp_path / "absent.onnx")
    assert error.value.code == "vad_missing"


def test_server_sends_phrases_as_json():
    recognized = []

    def recognize(samples: np.ndarray) -> str:
        assert samples.dtype == np.float32
        recognized.append(len(samples))
        return f"фраза {len(recognized)}"

    async def scenario() -> list[dict]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(server.run(0, recognize, lambda: loudness_vad, on_ready=ready.set_result))
        port = await ready
        messages = []

        async def next_matching(predicate) -> dict:
            async with asyncio.timeout(2):
                while True:
                    message = json.loads(await client.recv())
                    messages.append(message)
                    if predicate(message):
                        return message

        async with connect(f"ws://127.0.0.1:{port}") as client:
            # Финал прошлой фразы забираем до следующей: иначе он приходит в ожидание гипотезы.
            for _ in range(2):
                for frame in frames(pcm(1.0, True)):
                    await client.send(frame)
                await next_matching(lambda item: item.get("partial") is True)
                for frame in frames(pcm(0.6, False)):
                    await client.send(frame)
                await next_matching(lambda item: not item.get("partial"))
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return messages

    messages = asyncio.run(scenario())
    finals = [item for item in messages if not item.get("partial")]
    partials = [item for item in messages if item.get("partial")]
    assert [item["id"] for item in finals] == [1, 2]
    assert all(item["text"].startswith("фраза") for item in finals)
    assert set(finals[0]) == {"id", "start", "end", "text", "source"}
    assert finals[0]["source"] == "sys"
    assert finals[0]["start"] < finals[0]["end"] < finals[1]["start"]
    assert partials
    assert partials[0]["id"] == 1
    assert partials[0]["text"].startswith("фраза")
    assert messages[0]["partial"] is True


def test_partial_waits_half_a_second_and_does_not_queue():
    started = threading.Event()
    release = threading.Event()
    calls = 0

    def recognize(samples: np.ndarray) -> str:
        nonlocal calls
        calls += 1
        if calls == 1:
            started.set()
            release.wait(2)
        return "фраза"

    async def scenario() -> None:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(server.run(0, recognize, lambda: loudness_vad, on_ready=ready.set_result))
        port = await ready
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(2.0, True)):
                await client.send(frame)
            for _ in range(50):
                if started.is_set():
                    break
                await asyncio.sleep(0.02)
            assert started.is_set()
            await asyncio.sleep(0.05)
            # 2 с звука — это четыре шага по 500 мс, но вторая гипотеза в очередь не встаёт.
            assert calls == 1
            release.set()
            await client.send(server.END_MESSAGE)
            async with asyncio.timeout(2):
                async for raw in client:
                    if not json.loads(raw).get("partial"):
                        break
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task

    asyncio.run(scenario())
    assert calls >= 1


def test_running_partial_is_dropped_when_the_phrase_closes():
    state = {"calls": 0}
    started = threading.Event()

    def recognize(samples: np.ndarray) -> str:
        state["calls"] += 1
        if state["calls"] == 1:
            started.set()
            time.sleep(0.4)
            return "черновик"
        return "финал"

    async def scenario() -> list[str]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(server.run(0, recognize, lambda: loudness_vad, on_ready=ready.set_result))
        port = await ready
        texts = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(1.0, True)):
                await client.send(frame)
            for _ in range(50):
                if started.is_set():
                    break
                await asyncio.sleep(0.02)
            assert started.is_set()
            for frame in frames(pcm(0.6, False)):
                await client.send(frame)
            async with asyncio.timeout(2):
                while True:
                    message = json.loads(await client.recv())
                    texts.append(message["text"])
                    if not message.get("partial"):
                        break
            # Медленный черновик ещё спит. После финала он не должен доехать.
            try:
                extra = await asyncio.wait_for(client.recv(), 0.6)
            except TimeoutError:
                extra = None
            if extra is not None:
                texts.append(json.loads(extra)["text"])
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return texts

    texts = asyncio.run(scenario())
    assert "финал" in texts
    assert "черновик" not in texts


def test_empty_final_clears_shown_partial():
    muted = False

    def recognize(samples: np.ndarray) -> str:
        return "" if muted else "черновик"

    async def scenario() -> list[dict]:
        nonlocal muted
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(server.run(0, recognize, lambda: loudness_vad, on_ready=ready.set_result))
        port = await ready
        messages = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            async with asyncio.timeout(2):
                for frame in frames(pcm(1.0, True)):
                    await client.send(frame)
                messages.append(json.loads(await client.recv()))
                muted = True
                for frame in frames(pcm(0.6, False)):
                    await client.send(frame)
                while messages[-1]["text"]:
                    messages.append(json.loads(await client.recv()))
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return messages

    messages = asyncio.run(scenario())
    assert messages[0]["partial"] is True
    assert messages[0]["text"] == "черновик"
    assert messages[-1] == {**messages[-1], "id": 1, "text": "", "partial": True}


def test_server_closes_phrase_when_client_goes_quiet():
    async def scenario() -> dict:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(server.run(0, lambda samples: "тишина", lambda: loudness_vad, on_ready=ready.set_result))
        port = await ready
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(1.0, True)):
                await client.send(frame)
            async with asyncio.timeout(2):
                message = json.loads(await client.recv())
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return message

    assert asyncio.run(scenario())["text"] == "тишина"


def test_end_message_flushes_tail_and_closes():
    def slow_recognize(samples: np.ndarray) -> str:
        time.sleep(0.2)
        return "хвост"

    async def scenario() -> tuple[list[dict], int | None]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(server.run(0, slow_recognize, lambda: loudness_vad, on_ready=ready.set_result))
        port = await ready
        messages = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            # Без паузы в конце: фраза открыта, закрыть её должен только end.
            for frame in frames(pcm(0.5, True)):
                await client.send(frame)
            await client.send(server.END_MESSAGE)
            async with asyncio.timeout(5):
                async for message in client:
                    messages.append(json.loads(message))
            code = client.close_code
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return messages, code

    messages, code = asyncio.run(scenario())
    assert [m["text"] for m in messages] == ["хвост"]
    assert code == 1000


def test_delayed_final_reaches_socket_and_journal_if_client_waits(tmp_path):
    # Распознавание хвоста спит дольше мгновенного убийства процесса.
    # Клиент, который дождался закрытия после end, получает фразу и в сокете, и в файле сессии.
    def slow_recognize(samples: np.ndarray) -> str:
        time.sleep(0.5)
        return "последняя фраза"

    store = _store(tmp_path)
    journal = _journal(tmp_path, store)

    async def scenario() -> list[dict]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                slow_recognize,
                lambda: loudness_vad,
                on_ready=ready.set_result,
                journal=journal,
                settings=store,
            )
        )
        port = await ready
        messages = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(0.5, True)):
                await client.send(frame)
            await client.send(server.END_MESSAGE)
            async with asyncio.timeout(5):
                async for message in client:
                    messages.append(json.loads(message))
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return messages

    messages = asyncio.run(scenario())
    assert [item["text"] for item in messages] == ["последняя фраза"]
    assert _stored_texts(journal) == ["последняя фраза"]


def test_long_phrase_splits_on_words_and_stop_keeps_the_tail():
    def timed(samples: np.ndarray) -> TimedText:
        duration = len(samples) / SAMPLE_RATE
        words = []
        moment = 0.0
        index = 0
        while moment + 0.6 <= duration + 1e-3:
            words.append(Word(f"слово{index}", moment, moment + 0.6))
            moment += 0.6
            index += 1
        if duration - moment > 0.05:
            words.append(Word("обрыв", moment, duration))
        return TimedText(" ".join(word.text for word in words), tuple(words))

    async def scenario() -> list[dict]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                lambda samples: timed(samples).text,
                lambda: loudness_vad,
                max_phrase_s=2,
                on_ready=ready.set_result,
                timed=timed,
            )
        )
        port = await ready
        messages = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(3.3, True)):
                await client.send(frame)
            async with asyncio.timeout(5):
                while True:
                    message = json.loads(await client.recv())
                    messages.append(message)
                    if not message.get("partial"):
                        break
            await client.send(server.END_MESSAGE)
            async with asyncio.timeout(5):
                async for message in client:
                    messages.append(json.loads(message))
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return messages

    messages = asyncio.run(scenario())
    texts = [message["text"] for message in messages if not message.get("partial")]
    assert len(texts) >= 2
    assert all("обрыв" not in text for text in texts[:-1])
    assert "обрыв" in texts[-1]
    assert texts[0].split() == ["слово0", "слово1", "слово2"]
    assert messages[-1]["end"] == pytest.approx(3.3, abs=0.15)


def test_token_is_required_when_set():
    async def scenario() -> None:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(0, lambda samples: "", lambda: loudness_vad, on_ready=ready.set_result, token="secret")
        )
        port = await ready
        with pytest.raises(InvalidStatus) as error:
            async with connect(f"ws://127.0.0.1:{port}", additional_headers={"Authorization": "Bearer wrong"}):
                pass
        assert error.value.response.status_code == 401
        async with connect(f"ws://127.0.0.1:{port}", additional_headers={"Authorization": "Bearer secret"}):
            pass
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task

    asyncio.run(scenario())


def _store(tmp_path, **patch) -> SettingsStore:
    store = SettingsStore(tmp_path / "settings.json")
    # Гипотезы выключены: один вызов распознавателя на финал, порядок текстов стабильный.
    store.update({"partial_interval_ms": 0, **patch})
    return store


def _journal(tmp_path, store: SettingsStore) -> Journal:
    journal = Journal(tmp_path / "sub", tmp_path / "index.db", None)
    journal.bind(store)
    return journal


def _speak_twice(recognize, store: SettingsStore, journal: Journal) -> list[dict]:
    async def scenario() -> list[dict]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                recognize,
                lambda: loudness_vad,
                on_ready=ready.set_result,
                journal=journal,
                settings=store,
            )
        )
        port = await ready
        messages: list[dict] = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for _ in range(2):
                for frame in frames(pcm(1.0, True) + pcm(0.6, False)):
                    await client.send(frame)
            await client.send(server.END_MESSAGE)
            async with asyncio.timeout(5):
                async for raw in client:
                    messages.append(json.loads(raw))
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return messages

    return asyncio.run(scenario())


def _final_texts(messages: list[dict]) -> list[str]:
    return [item["text"] for item in messages if not item.get("partial")]


def _stored_texts(journal: Journal) -> list[str]:
    sessions = journal.sessions()
    if not sessions:
        return []
    return [item["text"] for item in journal.session(sessions[0]["id"])["phrases"]]


def test_repeated_natural_finals_both_reach_the_client_and_journal(tmp_path):
    store = _store(tmp_path)
    journal = _journal(tmp_path, store)
    messages = _speak_twice(lambda _samples: "Да.", store, journal)
    finals = [item for item in messages if not item.get("partial")]
    assert [item["text"] for item in finals] == ["Да.", "Да."]
    assert all(item["end"] - item["start"] >= 0.4 for item in finals)
    assert _stored_texts(journal) == ["Да.", "Да."]


def test_natural_finals_keep_a_shared_tail(tmp_path):
    store = _store(tmp_path)
    journal = _journal(tmp_path, store)
    script = ["Хорошо давайте так", "давайте так сделаем"]
    cursor = {"n": 0}

    def recognize(_samples: np.ndarray) -> str:
        text = script[cursor["n"]]
        cursor["n"] += 1
        return text

    assert _final_texts(_speak_twice(recognize, store, journal)) == script


def test_forced_cut_still_strips_the_repeated_word():
    def timed(samples: np.ndarray) -> TimedText:
        duration = len(samples) / SAMPLE_RATE
        # Хвост после реза короче лимита. Финал идёт через timed, не через recognize.
        if duration < 2.0:
            return TimedText(
                "слово2 хвост",
                (Word("слово2", 0.0, 0.3), Word("хвост", 0.4, min(0.8, duration))),
            )
        words = []
        moment = 0.0
        index = 0
        while moment + 0.6 <= duration + 1e-3:
            words.append(Word(f"слово{index}", moment, moment + 0.6))
            moment += 0.6
            index += 1
        if duration - moment > 0.05:
            words.append(Word("обрыв", moment, duration))
        return TimedText(" ".join(word.text for word in words), tuple(words))

    async def scenario() -> list[str]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                lambda _samples: "слово2 хвост",
                lambda: loudness_vad,
                max_phrase_s=2,
                on_ready=ready.set_result,
                timed=timed,
            )
        )
        port = await ready
        messages = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(3.3, True)):
                await client.send(frame)
            async with asyncio.timeout(5):
                while True:
                    message = json.loads(await client.recv())
                    messages.append(message)
                    if not message.get("partial"):
                        break
            await client.send(server.END_MESSAGE)
            async with asyncio.timeout(5):
                async for message in client:
                    messages.append(json.loads(message))
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return _final_texts(messages)

    texts = asyncio.run(scenario())
    assert texts[0] == "слово0 слово1 слово2"
    assert texts[-1] == "хвост"


def test_expand_strips_only_the_pieces_after_the_first(tmp_path):
    store = _store(tmp_path)
    blocked = threading.Event()
    state = {"n": 0}

    def recognize(_samples: np.ndarray) -> str:
        return "скажи раз"

    def timed(samples: np.ndarray) -> TimedText:
        duration = len(samples) / SAMPLE_RATE
        # Закрытая паузой фраза тоже идёт через timed.
        if duration < 1.2:
            return TimedText("скажи раз", (Word("скажи", 0.0, 0.3), Word("раз", 0.4, 0.7)))
        state["n"] += 1
        if state["n"] == 1:
            # Живое окно без второй границы: commit не случается, фраза доходит до _expand.
            blocked.set()
            return TimedText("мало", (Word("мало", 0.0, 0.2),))
        if len(samples) / SAMPLE_RATE + 1e-6 >= 2.0:
            return TimedText(
                "раз два край",
                (
                    Word("раз", 0.0, 0.4),
                    Word("два", 0.4, 0.8),
                    Word("край", 1.5, 1.9),
                ),
            )
        return TimedText("два три", (Word("два", 0.0, 0.3), Word("три", 0.3, 0.8)))

    async def scenario() -> list[str]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                recognize,
                lambda: loudness_vad,
                max_phrase_s=2,
                on_ready=ready.set_result,
                timed=timed,
                settings=store,
            )
        )
        port = await ready
        messages: list[dict] = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(0.8, True) + pcm(0.6, False) + pcm(2.4, True)):
                await client.send(frame)
            for _ in range(100):
                if blocked.is_set():
                    break
                await asyncio.sleep(0.02)
            assert blocked.is_set()
            for frame in frames(pcm(0.6, False)):
                await client.send(frame)
            await client.send(server.END_MESSAGE)
            async with asyncio.timeout(5):
                async for raw in client:
                    messages.append(json.loads(raw))
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return _final_texts(messages)

    assert asyncio.run(scenario()) == ["скажи раз", "раз два", "три"]


def test_latin_noise_is_omitted_only_when_short_phrases_are_dropped(tmp_path):
    def once(name: str, drop: bool) -> tuple[list[str], list[str]]:
        root = tmp_path / name
        store = _store(root, drop_short_phrases=drop)
        journal = _journal(root, store)

        async def scenario() -> list[dict]:
            ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
            task = asyncio.create_task(
                server.run(
                    0,
                    lambda _samples: "Oh.",
                    lambda: loudness_vad,
                    on_ready=ready.set_result,
                    journal=journal,
                    settings=store,
                )
            )
            port = await ready
            messages: list[dict] = []
            async with connect(f"ws://127.0.0.1:{port}") as client:
                for frame in frames(pcm(1.0, True) + pcm(0.6, False)):
                    await client.send(frame)
                await client.send(server.END_MESSAGE)
                async with asyncio.timeout(5):
                    async for raw in client:
                        messages.append(json.loads(raw))
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
            return messages

        messages = asyncio.run(scenario())
        return _final_texts(messages), _stored_texts(journal)

    dropped_socket, dropped_journal = once("on", True)
    kept_socket, kept_journal = once("off", False)
    assert dropped_socket == []
    assert dropped_journal == []
    assert kept_socket == ["Oh."]
    assert kept_journal == ["Oh."]


def test_crumb_follows_the_short_phrase_switch_and_dev_stays(tmp_path):
    def once(name: str, drop: bool, text: str) -> tuple[list[str], list[str]]:
        root = tmp_path / name
        store = _store(root, drop_short_phrases=drop)
        journal = _journal(root, store)
        messages = _speak_twice(lambda _samples: text, store, journal)
        return _final_texts(messages), _stored_texts(journal)

    assert once("crumb", True, "Де.") == ([], [])
    assert once("kept", False, "Де.") == (["Де.", "Де."], ["Де.", "Де."])
    assert once("dev", True, "Залей на dev") == (
        ["Залей на dev", "Залей на dev"],
        ["Залей на dev", "Залей на dev"],
    )


def test_period_before_a_capital_is_stored_as_two_lines(tmp_path):
    def timed(_samples: np.ndarray) -> TimedText:
        return TimedText(
            "Первое предложение. Второе тоже",
            (
                Word("Первое", 0.1, 0.4),
                Word("предложение.", 0.4, 0.9),
                Word("Второе", 1.0, 1.4),
                Word("тоже", 1.4, 1.7),
            ),
        )

    store = _store(tmp_path)
    journal = _journal(tmp_path, store)

    async def scenario() -> list[dict]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                lambda _samples: "не то",
                lambda: loudness_vad,
                on_ready=ready.set_result,
                journal=journal,
                settings=store,
                timed=timed,
            )
        )
        port = await ready
        messages: list[dict] = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(1.8, True) + pcm(0.6, False)):
                await client.send(frame)
            await client.send(server.END_MESSAGE)
            async with asyncio.timeout(5):
                async for raw in client:
                    messages.append(json.loads(raw))
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return messages

    messages = asyncio.run(scenario())
    finals = [item for item in messages if not item.get("partial")]
    assert [item["text"] for item in finals] == ["Первое предложение.", "Второе тоже"]
    assert finals[0]["start"] < finals[1]["start"]
    assert _stored_texts(journal) == ["Первое предложение.", "Второе тоже"]


def test_short_acknowledgement_is_stored(tmp_path):
    store = _store(tmp_path)
    journal = _journal(tmp_path, store)

    async def scenario() -> list[dict]:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                lambda _samples: "Вот",
                lambda: loudness_vad,
                on_ready=ready.set_result,
                journal=journal,
                settings=store,
            )
        )
        port = await ready
        messages: list[dict] = []
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(0.26, True) + pcm(0.4, False)):
                await client.send(frame)
            await client.send(server.END_MESSAGE)
            async with asyncio.timeout(5):
                async for raw in client:
                    messages.append(json.loads(raw))
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return messages

    messages = asyncio.run(scenario())
    finals = [item for item in messages if not item.get("partial")]
    assert [item["text"] for item in finals] == ["Вот"]
    assert finals[0]["end"] - finals[0]["start"] < 0.4
    assert _stored_texts(journal) == ["Вот"]
