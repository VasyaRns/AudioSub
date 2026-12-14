import asyncio
import threading

import pytest
from fastapi.testclient import TestClient

from service.api import create_app
from service.debug import diff_threads, sample_threads
from service.errors import ServiceError
from service.index import Journal


def test_service_cpu_window_matches_debug_percent():
    from service.index import service_cpu_percent

    marks: list[tuple[float, float]] = []
    assert service_cpu_percent(marks, 0.0, 1.0) is None
    # 0,95 с процессора за 5 с — 19%, как в срезе потоков.
    assert service_cpu_percent(marks, 5.0, 1.95) == 19.0
    short: list[tuple[float, float]] = []
    assert service_cpu_percent(short, 0.0, 0.0) is None
    assert service_cpu_percent(short, 2.0, 0.5) == 25.0


def test_thread_delta_is_user_plus_system():
    before = {1: (1.0, 0.25, "main"), 2: (0.0, 0.0, None)}
    after = {1: (1.2, 0.45, "main"), 2: (0.4, 0.1, "ort"), 3: (0.05, 0.0, None)}
    report = diff_threads(before, after, 5.0)
    by_id = {item["id"]: item for item in report["items"]}
    assert by_id[1]["cpu_s"] == pytest.approx(0.4)
    assert by_id[1]["user_s"] == pytest.approx(0.2)
    assert by_id[1]["system_s"] == pytest.approx(0.2)
    assert by_id[2]["cpu_s"] == pytest.approx(0.5)
    assert by_id[3]["cpu_s"] == pytest.approx(0.05)
    assert by_id[3]["name"] is None
    assert report["threads"] == 3
    assert report["items"][0]["id"] == 2
    assert report["cpu_s"] == pytest.approx(0.95)
    assert report["cpu_percent"] == pytest.approx(19.0)


def test_debug_route_is_absent_unless_enabled(tmp_path):
    journal = Journal(tmp_path / "sub", tmp_path / "index.db", None)
    client = TestClient(create_app(journal, None))
    response = client.get("/debug/threads")
    assert response.status_code == 404
    assert response.json()["error"]["code"] == "not_found"


def test_debug_route_returns_sampler(tmp_path, monkeypatch):
    async def fake() -> dict:
        return {"interval_s": 5.0, "threads": 1, "items": [{"id": 7, "name": "MainThread", "cpu_s": 0.5}]}

    monkeypatch.setattr("service.api.sample_threads", fake)
    journal = Journal(tmp_path / "sub", tmp_path / "index.db", None)
    client = TestClient(create_app(journal, None, debug=True))
    body = client.get("/debug/threads").json()
    assert body["threads"] == 1
    assert body["items"][0]["name"] == "MainThread"


def test_sample_attributes_burn_to_the_named_thread():
    # В песочнице task_for_pid запрещён, и psutil не видит свои потоки. Снаружи замер живой.
    try:
        asyncio.run(sample_threads(0))
    except ServiceError as error:
        pytest.skip(error.message)
    stop = threading.Event()

    def burn() -> None:
        while not stop.is_set():
            pass

    worker = threading.Thread(target=burn, name="cpu-burn", daemon=True)
    worker.start()
    try:
        report = asyncio.run(sample_threads(0.3))
    finally:
        stop.set()
        worker.join(timeout=1)
    hot = max(report["items"], key=lambda item: item["cpu_s"])
    assert "cpu-burn" in (hot["name"] or "")
    assert hot["cpu_s"] > 0.05
    assert report["threads"] == len(report["items"])
    assert report["vad"]["calls"] == 0
