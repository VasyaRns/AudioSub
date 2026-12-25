import asyncio
import json

import numpy as np
import pytest
from websockets.asyncio.client import connect

from service import server
from service.vad import SAMPLE_RATE

FRAME_BYTES = 960  # 30 мс s16le 16 кГц


def loudness_vad(hop: np.ndarray) -> float:
    return 0.9 if np.abs(hop).max() > 0.05 else 0.0


def pcm(seconds: float, loud: bool) -> bytes:
    count = int(seconds * SAMPLE_RATE)
    return np.full(count, 8000 if loud else 0, dtype="<i2").tobytes()


def frames(data: bytes) -> list[bytes]:
    return [data[offset : offset + FRAME_BYTES] for offset in range(0, len(data), FRAME_BYTES)]


def test_channel_from_path():
    assert server.channel_from_path("/") == "sys"
    assert server.channel_from_path("/?source=sys") == "sys"
    assert server.channel_from_path("/?source=mic") == "mic"
    assert server.channel_from_path("/?source=other") == "sys"


def test_two_sockets_stamp_source_and_share_session(tmp_path):
    from service.index import Journal

    def recognize(samples):
        return "одна фраза"

    async def scenario():
        journal = Journal(tmp_path / "sub", tmp_path / "index.db", None)
        journal.open()
        ready = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(0, recognize, lambda: loudness_vad, on_ready=ready.set_result, journal=journal)
        )
        port = await ready
        async with connect(f"ws://127.0.0.1:{port}") as sys_client, connect(
            f"ws://127.0.0.1:{port}?source=mic"
        ) as mic_client:
            for client in (sys_client, mic_client):
                for frame in frames(pcm(1.0, True)):
                    await client.send(frame)
                for frame in frames(pcm(0.6, False)):
                    await client.send(frame)
            sys_final = json.loads(await sys_client.recv())
            while sys_final.get("partial"):
                sys_final = json.loads(await sys_client.recv())
            mic_final = json.loads(await mic_client.recv())
            while mic_final.get("partial"):
                mic_final = json.loads(await mic_client.recv())
            await sys_client.send("end")
            await mic_client.send("end")
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return sys_final, mic_final, journal

    sys_final, mic_final, journal = asyncio.run(scenario())
    assert sys_final["source"] == "sys"
    assert mic_final["source"] == "mic"
    sessions = journal.sessions()
    assert len(sessions) == 1
    texts = [item["text"] for item in journal.session(sessions[0]["id"])["phrases"]]
    assert texts == ["одна фраза", "одна фраза"]
