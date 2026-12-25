import asyncio
import json
import sqlite3
from datetime import datetime

import numpy as np
import pytest
from fastapi.testclient import TestClient
from websockets.asyncio.client import connect

from service import server
from service.api import create_app
from service.index import Journal
from service.settings import SettingsStore, apply_glossary, defaults
from service.vad import SAMPLE_RATE


def loudness_vad(hop: np.ndarray) -> float:
    return 0.9 if np.abs(hop).max() > 0.05 else 0.0


def pcm(seconds: float, loud: bool) -> bytes:
    count = int(seconds * SAMPLE_RATE)
    return np.full(count, 8000 if loud else 0, dtype="<i2").tobytes()


def frames(data: bytes) -> list[bytes]:
    return [data[offset : offset + 960] for offset in range(0, len(data), 960)]


def test_pause_and_partial_interval_stay_in_range(tmp_path):
    from service.errors import ServiceError

    store = SettingsStore(tmp_path / "settings.json")
    saved = store.update({"pause_ms": 400, "partial_interval_ms": 0})
    assert saved["pause_ms"] == 400
    assert saved["partial_interval_ms"] == 0
    with pytest.raises(ServiceError):
        store.update({"pause_ms": 50})
    with pytest.raises(ServiceError):
        store.update({"partial_interval_ms": 320})
    assert SettingsStore(store.path).load()["pause_ms"] == 400


def test_missing_file_is_defaults_and_stays_missing(tmp_path):
    path = tmp_path / "settings.json"
    store = SettingsStore(path)
    assert store.load() == defaults()
    assert not path.exists()


def test_put_roundtrip_and_invalid_field(tmp_path):
    folder, database = tmp_path / "sub", tmp_path / "index.db"
    store = SettingsStore(tmp_path / "settings.json")
    journal = Journal(folder, database, None)
    journal.bind(store)
    client = TestClient(create_app(journal, None, settings=store))
    with client:
        assert client.get("/settings").json()["format"] == "md"
        assert not store.path.exists()
        saved = client.put("/settings", json={"glossary": [{"from": "ну", "to": ""}, {"from": "иван", "to": "Иван"}]})
        assert saved.status_code == 200
        body = saved.json()
        assert body["glossary"] == [{"from": "ну", "to": ""}, {"from": "иван", "to": "Иван"}]
        assert body["pause_on_silence"] is True
        assert client.get("/settings").json()["glossary"] == body["glossary"]
        again = SettingsStore(store.path).load()
        assert again["glossary"] == body["glossary"]
        rejected = client.put("/settings", json={"format": "docx"})
        assert rejected.status_code == 400
        assert rejected.json()["error"]["code"] == "invalid_settings"
        assert SettingsStore(store.path).load()["format"] == "md"


def test_glossary_replaces_filler_and_names_without_touching_longer_words():
    rules = [{"from": "ну", "to": ""}, {"from": "иван", "to": "Иван"}, {"from": "ну да", "to": "да"}]
    assert apply_glossary("Ну, Иван сказал нужен", rules) == "Иван сказал нужен"
    assert apply_glossary("ну да Иван", rules) == "да Иван"


def test_recorded_phrase_keeps_glossary(tmp_path):
    text = apply_glossary(
        "ну Маша сказала",
        [{"from": "ну", "to": ""}, {"from": "маша", "to": "Маша"}],
    )
    assert text == "Маша сказала"
    folder, database = tmp_path / "sub", tmp_path / "index.db"
    journal = Journal(folder, database, None)
    session_id = journal.begin_session(datetime(2026, 12, 10, 10, 52))
    journal.append_phrase(session_id, 1.2, 2.4, text, 15)
    written = (folder / f"{session_id}.md").read_text(encoding="utf-8")
    assert "Маша сказала" in written
    assert "ну" not in written.lower()
    detail = journal.session(session_id)
    assert detail["phrases"][0]["text"] == "Маша сказала"
    connection = sqlite3.connect(database)
    assert connection.execute("SELECT text FROM phrases").fetchone()[0] == "Маша сказала"
    connection.close()


def test_silence_does_not_create_a_session_until_the_first_phrase(tmp_path):
    folder, database = tmp_path / "sub", tmp_path / "index.db"
    journal = Journal(folder, database, None)
    session_id = journal.begin_session(datetime(2026, 12, 10, 10, 52), defer=True)
    journal.end_session(session_id)
    assert not folder.exists() or list(folder.iterdir()) == []
    assert journal.sessions() == []

    session_id = journal.begin_session(datetime(2026, 12, 10, 11, 0), defer=True, file_format="txt")
    journal.append_phrase(session_id, 1, 2, "текст", 10)
    journal.end_session(session_id)
    text = (folder / f"{session_id}.txt").read_text(encoding="utf-8")
    assert text.startswith("2026-12-10 11:00\n")
    assert "[11:00:01] текст\n" in text
    assert journal.session(session_id)["session"]["name"] == "2026-12-10 11:00"


def test_srt_keeps_milliseconds_after_rebuild(tmp_path):
    folder, database = tmp_path / "sub", tmp_path / "index.db"
    journal = Journal(folder, database, None)
    session_id = journal.begin_session(datetime(2026, 12, 10, 10, 52), file_format="srt")
    journal.append_phrase(session_id, 1.25, 3.5, "фраза", 20)
    journal.end_session(session_id)
    cue = (folder / f"{session_id}.srt").read_text(encoding="utf-8")
    assert "00:00:01,250 --> 00:00:03,500" in cue
    assert "фраза" in cue
    for extra in (database, database.with_name(database.name + "-wal"), database.with_name(database.name + "-shm")):
        extra.unlink(missing_ok=True)
    restored = Journal(folder, database, None)
    restored.open()
    phrase = restored.session(session_id)["phrases"][0]
    assert phrase["start_ms"] == 1250
    assert phrase["end_ms"] == 3500
    assert phrase["text"] == "фраза"


def test_retention_deletes_old_sessions(tmp_path):
    folder, database = tmp_path / "sub", tmp_path / "index.db"
    folder.mkdir()
    (folder / "2020-01-01_00-00.md").write_text("# Старое\n[00:00:01] давно\n", encoding="utf-8")
    kept = datetime.now().replace(second=0, microsecond=0)
    name = kept.strftime("%Y-%m-%d_%H-%M.md")
    (folder / name).write_text(f"# Сегодня\n[{kept.strftime('%H:%M:%S')}] сейчас\n", encoding="utf-8")
    store = SettingsStore(tmp_path / "settings.json")
    store.update({"retention_days": 30})
    journal = Journal(folder, database, None)
    journal.bind(store)
    journal.open()
    names = sorted(path.name for path in folder.iterdir())
    assert names == [name]
    assert [item["id"] for item in journal.sessions()] == [kept.strftime("%Y-%m-%d_%H-%M")]


def test_server_writes_glossary_into_the_file_and_socket(tmp_path):
    store = SettingsStore(tmp_path / "settings.json")
    store.update(
        {
            "glossary": [{"from": "ну", "to": ""}, {"from": "иван", "to": "Иван"}],
            "pause_on_silence": True,
            "format": "md",
        }
    )
    folder, database = tmp_path / "sub", tmp_path / "index.db"
    journal = Journal(folder, database, None)
    journal.bind(store)

    async def scenario() -> str:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                lambda _samples: "ну Иван нужен",
                lambda: loudness_vad,
                on_ready=ready.set_result,
                journal=journal,
                settings=store,
            )
        )
        port = await ready
        async with connect(f"ws://127.0.0.1:{port}") as client:
            speech = pcm(0.5, False) + pcm(1.0, True) + pcm(0.6, False)
            for frame in frames(speech):
                await client.send(frame)
            async with asyncio.timeout(5):
                while True:
                    message = json.loads(await client.recv())
                    if not message.get("partial"):
                        break
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return message["text"]

    assert asyncio.run(scenario()) == "Иван нужен"
    files = list(folder.glob("*.md"))
    assert len(files) == 1
    written = files[0].read_text(encoding="utf-8")
    assert "Иван нужен" in written
    assert "ну " not in written.lower()
    assert journal.sessions()[0]["phrases"] >= 1
    phrase = journal.session(journal.sessions()[0]["id"])["phrases"][0]["text"]
    assert phrase == "Иван нужен"


def test_silence_over_the_socket_leaves_no_file(tmp_path):
    store = SettingsStore(tmp_path / "settings.json")
    store.update({"pause_on_silence": True})
    folder, database = tmp_path / "sub", tmp_path / "index.db"
    journal = Journal(folder, database, None)

    async def scenario() -> None:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                lambda _samples: "не должно",
                lambda: loudness_vad,
                on_ready=ready.set_result,
                journal=journal,
                settings=store,
            )
        )
        port = await ready
        async with connect(f"ws://127.0.0.1:{port}") as client:
            for frame in frames(pcm(0.5, False)):
                await client.send(frame)
            await client.send("end")
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task

    asyncio.run(scenario())
    assert not folder.exists() or list(folder.glob("*")) == []


def test_one_word_acknowledgement_is_kept_when_the_audio_is_short():
    assert server.is_kept_acknowledgement("Вот.")
    assert server.is_kept_acknowledgement("да")
    assert not server.is_kept_acknowledgement("Спасибо.")
    assert not server.is_kept_acknowledgement("да ну")


def test_short_final_rule_and_it_is_not_stored(tmp_path):
    assert server.is_short_final("я", 0.0, 2.0)
    assert server.is_short_final("ок", 0.0, 0.39)
    assert not server.is_short_final("ок", 0.0, 0.4)
    assert not server.is_short_final("ок", 1.0, 2.0)

    store = SettingsStore(tmp_path / "settings.json")
    assert store.load()["drop_short_phrases"] is True
    folder, database = tmp_path / "sub", tmp_path / "index.db"
    journal = Journal(folder, database, None)
    journal.bind(store)

    async def once(text: str) -> str:
        ready: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(
            server.run(
                0,
                lambda _samples: text,
                lambda: loudness_vad,
                on_ready=ready.set_result,
                journal=journal,
                settings=store,
            )
        )
        port = await ready
        heard = ""
        async with connect(f"ws://127.0.0.1:{port}") as client:
            speech = pcm(0.26, True) + pcm(0.4, False)
            for frame in frames(speech):
                await client.send(frame)
            async with asyncio.timeout(5):
                while True:
                    message = json.loads(await client.recv())
                    if not message.get("partial"):
                        heard = message["text"]
                        break
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return heard

    # «я» теперь согласие и пишется даже коротким. «то» в список не входит.
    assert asyncio.run(once("то")) == "то"
    assert journal.sessions() == []
    assert not folder.exists() or list(folder.glob("*.md")) == []

    store.update({"drop_short_phrases": False})
    assert asyncio.run(once("я")) == "я"
    files = list(folder.glob("*.md"))
    assert len(files) == 1
    assert "я" in files[0].read_text(encoding="utf-8")
    assert journal.sessions()[0]["phrases"] == 1


@pytest.mark.parametrize("text", ["Oh.", "I tino.", "Mm-hmmu.", "OK", "T tere all.", "ta re al no"])
def test_short_latin_is_noise(text):
    assert server.is_latin_noise(text)


@pytest.mark.parametrize("text", ["Postman", "Да.", "Oh да", "Postman API", "5", "a b c d e"])
def test_short_latin_keeps_real_words(text):
    assert not server.is_latin_noise(text)


def test_glossary_term_is_not_latin_noise():
    assert server.is_latin_noise("OK")
    assert not server.is_latin_noise("OK", ["OK"])


@pytest.mark.parametrize(
    "text",
    [
        "Залей на dev",
        "Создай PR",
        "Postman",
        "Jira",
        "API key",
        "5 тыс. рублей",
        "версия 2.5",
        "в 10.30",
    ],
)
def test_real_phrases_survive_latin_filters(text):
    assert server.strip_mixed_latin(text) == text
    assert not server.is_latin_noise(text)
    assert not server.is_cyrillic_crumb(text)


def test_mixed_phrase_drops_only_short_lowercase_latin():
    assert server.strip_mixed_latin("Да w chap.") == "Да chap."
    assert server.strip_mixed_latin("на ok и id") == "на ok и id"
    assert server.strip_mixed_latin("код xx тут", ["xx"]) == "код xx тут"


@pytest.mark.parametrize("text", ["Де.", "Та.", "сё."])
def test_cyrillic_crumb_is_noise(text):
    assert server.is_cyrillic_crumb(text)


@pytest.mark.parametrize("text", ["Да.", "Вот.", "Ага.", "на."])
def test_short_russian_words_are_not_crumbs(text):
    assert not server.is_cyrillic_crumb(text)


def test_subtitle_overlay_settings_clamp_and_defaults(tmp_path):
    from service.errors import ServiceError

    store = SettingsStore(tmp_path / "settings.json")
    fresh = store.load()
    assert fresh["subtitle_font_size"] == 30
    assert fresh["subtitle_opacity"] == 0.78
    assert fresh["subtitle_lines"] == 2
    assert fresh["subtitle_width"] == 50
    assert fresh["subtitle_fit"] is False
    assert fresh["drop_short_phrases"] is True
    saved = store.update(
        {
            "subtitle_font_size": 40,
            "subtitle_width": 30,
            "subtitle_fit": True,
            "subtitle_lines": 1,
        }
    )
    assert saved["subtitle_font_size"] == 40
    assert saved["subtitle_width"] == 30
    assert saved["subtitle_fit"] is True
    assert saved["subtitle_lines"] == 1
    assert SettingsStore(store.path).load()["subtitle_width"] == 30
    assert store.update({"subtitle_font_size": 48})["subtitle_font_size"] == 48
    assert store.update({"subtitle_font_size": 80})["subtitle_font_size"] == 50
    assert store.update({"subtitle_font_size": 10})["subtitle_font_size"] == 18
    with pytest.raises(ServiceError):
        store.update({"subtitle_width": 29})
    with pytest.raises(ServiceError):
        store.update({"subtitle_width": 80.5})
    with pytest.raises(ServiceError):
        store.update({"subtitle_fit": 1})
    store.path.write_text('{"subtitle_font_size": 30, "format": "txt"}\n', encoding="utf-8")
    loaded = SettingsStore(store.path).load()
    assert loaded["subtitle_font_size"] == 30
    assert loaded["subtitle_width"] == 50
    assert loaded["subtitle_fit"] is False
    assert loaded["format"] == "txt"


def test_caption_defaults_and_microphone_off(tmp_path):
    from service.errors import ServiceError

    store = SettingsStore(tmp_path / "settings.json")
    document = store.load()
    assert document["microphone_enabled"] is False
    assert document["subtitle_font_size"] == 30
    assert document["subtitle_opacity"] == 0.78
    assert document["subtitle_lines"] == 2
    assert document["subtitle_sys_color"] == "#FFFFFF"
    assert document["subtitle_mic_color"] == "#9FE8C7"
    assert document["subtitle_background"] == "#000000"
    assert document["subtitle_collapse_s"] == 6
    assert document["subtitle_autohide"] is False
    assert document["subtitle_autohide_s"] == 4
    assert document["subtitle_text_opacity"] == 1
    saved = store.update({"microphone_enabled": True, "subtitle_lines": 6, "subtitle_font_size": 18})
    assert saved["microphone_enabled"] is True
    assert saved["subtitle_lines"] == 6
    with pytest.raises(ServiceError):
        store.update({"subtitle_lines": 7})
    with pytest.raises(ServiceError):
        store.update({"subtitle_collapse_s": 0})
    old = tmp_path / "old.json"
    old.write_text('{"subtitle_font_size": 22, "subtitle_opacity": 0.7, "subtitle_lines": 3}\n', encoding="utf-8")
    loaded = SettingsStore(old).load()
    assert loaded["subtitle_font_size"] == 22
    assert loaded["subtitle_lines"] == 3
    assert loaded["microphone_enabled"] is False
