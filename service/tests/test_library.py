import json
import sqlite3
from datetime import datetime
from io import StringIO
from pathlib import Path

from fastapi.testclient import TestClient

from service.api import create_app
from service.index import Journal, percentile
from service.main import main

FIRST = """\
# Разговор про приложение
[10:52:00] Напишешь агента, который будет отвечать пользователю в приложении
[10:52:30] Приложение не требует никакого реального чата
"""

SECOND = """\
# Другая сессия
[10:31:00] запустить модель локально и работать в приложении без сети
[10:43:00] дальше про другое
"""


def invoke(args):
    stdout, stderr = StringIO(), StringIO()
    from contextlib import redirect_stderr, redirect_stdout

    with redirect_stdout(stdout), redirect_stderr(stderr):
        code = main(args)
    lines = [line for line in stdout.getvalue().splitlines() if line.strip()]
    assert len(lines) == 1, stdout.getvalue()
    return code, json.loads(lines[0]), stderr.getvalue()


def write(folder: Path, name: str, text: str) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    (folder / name).write_text(text, encoding="utf-8")


def paths(tmp_path: Path) -> tuple[Path, Path]:
    return tmp_path / "sub", tmp_path / "index.db"


def client_for(tmp_path: Path, token: str | None = None) -> tuple[Path, TestClient]:
    folder, database = paths(tmp_path)
    journal = Journal(folder, database, None)
    return folder, TestClient(create_app(journal, token))


def wipe(database: Path) -> None:
    if database.exists():
        connection = sqlite3.connect(database)
        connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        connection.close()
    for extra in (database, Path(str(database) + "-wal"), Path(str(database) + "-shm")):
        extra.unlink(missing_ok=True)


def test_prefix_search_is_case_insensitive(tmp_path):
    folder, client = client_for(tmp_path)
    write(folder, "2026-12-10_10-52.md", FIRST)
    write(folder, "2026-12-10_10-31.md", SECOND)
    write(folder, "2026-12-10_09-00.md", "[09:00:00] неприложение остаётся дома\n")
    write(folder, "notes.md", "[09:00:00] приложение в заметке\n")
    with client:
        body = client.get("/search", params={"q": "приложе"}).json()
        assert body == [
            {"session_id": "2026-12-10_10-52", "phrase_ns": [1, 2]},
            {"session_id": "2026-12-10_10-31", "phrase_ns": [1]},
        ]
        assert client.get("/search", params={"q": "ПРИЛОЖЕ"}).json() == body
        assert client.get("/search", params={"q": "ложе"}).json() == []
        both = client.get("/search", params={"q": "приложе сети"}).json()
        assert both == [{"session_id": "2026-12-10_10-31", "phrase_ns": [1]}]
        assert client.get("/search", params={"q": '"*():'}).json() == []
        sessions = client.get("/sessions").json()
        assert [item["id"] for item in sessions] == [
            "2026-12-10_10-52",
            "2026-12-10_10-31",
            "2026-12-10_09-00",
        ]
        assert sessions[0]["name"] == "Разговор про приложение"
        assert sessions[0]["phrases"] == 2
        assert sessions[0]["model_id"] is None


def test_empty_query_and_bad_date(tmp_path):
    _, client = client_for(tmp_path)
    with client:
        empty = client.get("/search", params={"q": "   "})
        assert empty.status_code == 400
        assert empty.json()["error"]["code"] == "query_empty"
        bad = client.get("/sessions", params={"from": "10.12.2026"})
        assert bad.status_code == 400
        assert bad.json()["error"]["code"] == "invalid_date"
        flipped = client.get("/sessions", params={"from": "2026-12-11", "to": "2026-12-09"})
        assert flipped.status_code == 400
        missing = client.get("/sessions/nope")
        assert missing.status_code == 404
        assert client.get("/missing").status_code == 404


def test_date_filter_uses_session_start(tmp_path):
    folder, client = client_for(tmp_path)
    write(folder, "2026-12-09_09-00.md", "[09:00:00] вчерашнее приложение\n")
    write(folder, "2026-12-10_10-00.md", "[10:00:00] сегодняшнее приложение\n")
    with client:
        today = client.get("/sessions", params={"from": "2026-12-10", "to": "2026-12-10"}).json()
        yesterday = client.get("/sessions", params={"to": "2026-12-09"}).json()
        assert [item["id"] for item in today] == ["2026-12-10_10-00"]
        assert [item["id"] for item in yesterday] == ["2026-12-09_09-00"]


def test_delete_and_rename_without_restart(tmp_path):
    folder, client = client_for(tmp_path)
    source = folder
    write(source, "2026-12-10_10-00.md", "# Черновик\n[10:00:00] новое приложение\n")
    with client:
        assert [item["id"] for item in client.get("/sessions").json()] == ["2026-12-10_10-00"]
        path = source / "2026-12-10_10-00.md"
        renamed = source / "2026-12-10_11-00.md"
        path.rename(renamed)
        assert [item["id"] for item in client.get("/sessions").json()] == ["2026-12-10_11-00"]
        assert client.get("/search", params={"q": "приложе"}).json() == [
            {"session_id": "2026-12-10_11-00", "phrase_ns": [1]}
        ]
        renamed.unlink()
        assert client.get("/sessions").json() == []
        assert client.get("/search", params={"q": "приложе"}).json() == []


def test_deferred_session_of_same_minute_is_active(tmp_path):
    folder, database = paths(tmp_path)
    journal = Journal(folder, database, None)
    moment = datetime(2026, 12, 10, 10, 52)
    session_id = journal.begin_session(moment)
    journal.append_phrase(session_id, 1.0, 2.0, "первая запись", 100)
    journal.end_session(session_id)
    assert journal.sessions()[0]["active"] is False

    deferred = journal.begin_session(moment, defer=True)
    assert deferred == session_id
    assert [item["active"] for item in journal.sessions()] == [True]
    assert journal.session(session_id)["session"]["active"] is True

    live = journal.begin_session(datetime(2026, 12, 10, 11, 0))
    flags = {item["id"]: item["active"] for item in journal.sessions()}
    assert flags == {session_id: True, live: True}

    journal.end_session(deferred)
    journal.end_session(live)
    assert [item["active"] for item in journal.sessions()] == [False, False]


def test_mic_marker_is_stored_but_stripped_from_text(tmp_path):
    from service.library.text import phrase_lines, phrase_records, split_source

    started = datetime(2026, 12, 10, 10, 52)
    text = "# 2026-12-10 10:52\n[10:52:01] системная\n[10:52:02] {mic} с микрофона\n"
    assert split_source("{mic} с микрофона") == ("mic", "с микрофона")
    assert split_source("системная") == ("sys", "системная")
    assert [body for _, body in phrase_lines(text, started)] == ["системная", "с микрофона"]
    assert phrase_records(text, started)[1][2] == "mic"

    folder, database = paths(tmp_path)
    journal = Journal(folder, database, None)
    session_id = journal.begin_session(datetime(2026, 12, 10, 10, 52, 40))
    journal.append_phrase(session_id, 1.0, 2.0, "системная", 10, source="sys")
    attached = journal.attach_session(session_id)
    assert attached == session_id
    assert journal.live_session_id() == session_id
    journal.append_phrase(session_id, 2.0, 3.0, "с микрофона", 11, source="mic")
    journal.end_session(session_id)
    journal.end_session(session_id)
    raw = (folder / f"{session_id}.md").read_text(encoding="utf-8")
    assert "[10:52:01] системная\n" in raw
    assert "[10:52:02] {mic} с микрофона\n" in raw
    detail = journal.session(session_id)
    assert [item["text"] for item in detail["phrases"]] == ["системная", "с микрофона"]
    connection = sqlite3.connect(database)
    assert [row[0] for row in connection.execute("SELECT source FROM phrases ORDER BY n")] == ["sys", "mic"]
    connection.close()

    wipe(database)
    restored = Journal(folder, database, None)
    restored.open()
    rebuilt = restored.session(session_id)
    assert [item["text"] for item in rebuilt["phrases"]] == ["системная", "с микрофона"]
    connection = sqlite3.connect(database)
    assert [row[0] for row in connection.execute("SELECT source FROM phrases ORDER BY n")] == ["sys", "mic"]
    connection.close()


def test_deferred_attach_keeps_session_until_every_holder_leaves(tmp_path):
    folder, database = paths(tmp_path)
    journal = Journal(folder, database, None)
    session_id = journal.begin_session(datetime(2026, 12, 10, 10, 52), defer=True)
    attached = journal.attach_session(session_id)
    assert attached == session_id
    assert journal.live_session_id() == session_id
    assert not folder.exists() or list(folder.iterdir()) == []

    journal.end_session(session_id)
    assert journal.live_session_id() == session_id
    assert not folder.exists() or list(folder.iterdir()) == []

    journal.append_phrase(session_id, 1.0, 2.0, "с микрофона", 10, source="mic")
    journal.end_session(session_id)
    raw = (folder / f"{session_id}.md").read_text(encoding="utf-8")
    assert "{mic} с микрофона" in raw
    assert journal.session(session_id)["phrases"][0]["text"] == "с микрофона"


def test_rebuild_drops_subsecond_fields(tmp_path):
    folder, database = paths(tmp_path)
    journal = Journal(folder, database, "gigaam-v3-e2e-ctc")
    session_id = journal.begin_session(datetime(2026, 12, 10, 10, 52, 40))
    journal.append_phrase(session_id, 1.234, 2.5, "приложение", 180)
    journal.end_session(session_id)
    text = (folder / f"{session_id}.md").read_text(encoding="utf-8")
    assert text == "# 2026-12-10 10:52\n[10:52:01] приложение\n"
    assert "gigaam" not in text
    connection = sqlite3.connect(database)
    assert connection.execute("SELECT start_ms, end_ms, latency_ms FROM phrases").fetchone() == (1234, 2500, 180)
    assert connection.execute("SELECT model_id FROM sessions").fetchone()[0] == "gigaam-v3-e2e-ctc"
    connection.close()

    wipe(database)
    restored = Journal(folder, database, None)
    restored.open()
    detail = restored.session(session_id)
    assert detail["session"]["name"] == "2026-12-10 10:52"
    assert detail["session"]["model_id"] is None
    assert detail["phrases"] == [
        {
            "n": 1,
            "ts": "2026-12-10T10:52:01",
            "start_ms": 1000,
            "end_ms": 1000,
            "text": "приложение",
        }
    ]
    connection = sqlite3.connect(database)
    assert connection.execute("SELECT latency_ms FROM phrases").fetchone()[0] is None
    connection.close()


def test_stats_percentiles_ignore_rebuilt_rows(tmp_path):
    folder, database = paths(tmp_path)
    write(folder, "2026-12-10_09-00.md", "[09:00:00] строка без задержки\n")
    journal = Journal(folder, database, "gigaam-v3-e2e-ctc")
    session_id = journal.begin_session()
    for latency in range(1, 101):
        journal.append_phrase(session_id, latency / 1000, latency / 1000 + 0.2, f"фраза {latency}", latency)
    journal.end_session(session_id)
    stats = journal.stats(7)
    assert stats["latency_ms"] == {"p50": percentile(list(range(1, 101)), 50), "p95": percentile(list(range(1, 101)), 95)}
    assert stats["latency_ms"] == {"p50": 50, "p95": 95}
    assert stats["today"]["phrases"] >= 100
    assert len(stats["days"]) == 7
    assert stats["days"][-1]["date"] == datetime.now().date().isoformat()
    assert stats["days"][0]["date"] != stats["days"][-1]["date"]


def test_midnight_rollover_extends_duration(tmp_path):
    folder, client = client_for(tmp_path)
    write(folder, "2026-12-10_23-50.md", "[23:50:00] первая\n[00:10:00] вторая фраза\n")
    with client:
        detail = client.get("/sessions/2026-12-10_23-50").json()
        assert detail["session"]["started_at"] == "2026-12-10T23:50:00"
        assert detail["session"]["duration_s"] == 20 * 60
        assert detail["session"]["phrases"] == 2
        assert detail["session"]["words"] == 3
        raw = client.get("/sessions/2026-12-10_23-50/raw")
        assert raw.status_code == 200
        assert raw.headers["content-type"].startswith("text/markdown")
        assert "вторая фраза" in raw.text


def test_token_required(tmp_path):
    folder, client = client_for(tmp_path, token="secret")
    write(folder, "2026-12-10_10-00.md", "[10:00:00] приложение\n")
    with client:
        denied = client.get("/search", params={"q": "приложе"})
        assert denied.status_code == 401
        assert denied.json()["error"]["code"] == "unauthorized"
        allowed = client.get("/search", params={"q": "приложе"}, headers={"Authorization": "Bearer secret"})
        assert allowed.status_code == 200
        assert allowed.json() == [{"session_id": "2026-12-10_10-00", "phrase_ns": [1]}]


def test_http_port_rejected():
    code, body, _ = invoke(["serve", "--port", "0", "--http-port", "70000", "--json"])
    assert code == 1
    assert body["error"]["code"] == "invalid_port"
