import asyncio
import json
import time

import numpy as np
import pytest
from websockets.asyncio.client import connect
from websockets.exceptions import InvalidStatus

from service import server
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
    assert set(finals[0]) == {"id", "start", "end", "text"}
    assert finals[0]["start"] < finals[0]["end"] < finals[1]["start"]
    assert partials
    assert partials[0]["id"] == 1
    assert partials[0]["text"].startswith("фраза")
    assert messages[0]["partial"] is True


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
