# Live Captions Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Сделать нативное плавающее окно субтитров со стабильным текстом, двумя областями `sys`/`mic` и опциональным микрофоном, не меняя модель распознавания и захват системного звука.

**Architecture:** Python остаётся владельцем распознавания. Два WebSocket к одному `serve` несут `source`. Swift собирает гипотезы редьюсером, считает области и рисует текущий `NSPanel`. Микрофон выключен по умолчанию.

**Tech Stack:** Swift 6, macOS 15+, AppKit `NSPanel`, AVFAudio `AVAudioEngine` + `AVAudioSinkNode`, Python 3.12, websockets 17.4, pytest, XCTest.

## Global Constraints

- Спека: `docs/superpowers/specs/2026-12-22-live-captions-design.md`.
- macOS 15+, Swift 6, `SWIFT_STRICT_CONCURRENCY = complete`.
- Python-сервис запускается нативно, не в Docker.
- Модель GigaAM, ScreenCaptureKit, markdown как источник правды не заменять.
- Не добавлять диаризацию, метки «Я»/«Система» в субтитр, LLM, эмбеддинги, Docker.
- `microphone_enabled` по умолчанию `false`. Показ субтитров не стартует запись и не спрашивает микрофон.
- Кадр сокета сохраняет `{id, start, end, text, partial?}` и добавляет `source`. Нет поля — клиент считает `sys`.
- Query: `ws://127.0.0.1:<port>?source=mic`. Нет параметра или `source=sys` — канал `sys`. В websockets 17.4 путь с query лежит в `connection.request.path`.
- Файл: `sys` как `[HH:MM:SS] текст`, `mic` как `[HH:MM:SS] {mic} текст`. В srt тело блока `mic` начинается с `{mic} `.
- Второй сокет присоединяется к уже активной сессии. `append_phrase` сериализует номер фразы.
- Новые Swift-файлы добавлять в `app/AudioSub.xcodeproj/project.pbxproj` явно. Следующие свободные id: `A100000000000000000000B0` и далее.
- Захват микрофона: `AVAudioEngine.inputNode` → `AVAudioSinkNode`. `installTap` в SDK 27 помечен deprecated; `installAudioTap` доступен только с macOS 27, цель проекта — macOS 15. Разрешение: `AVAudioApplication.requestRecordPermission()`.
- Тайминги только из спеки, один тип `CaptionTiming`.
- Коммиты не делать, пока пользователь отдельно не попросит. Шаг Commit в задачах пропускать.
- Команды: `cd service && uv run pytest`; сборка и тесты — блок ниже.

```bash
xcodebuild -project app/AudioSub.xcodeproj -scheme AudioSub -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build \
  CODE_SIGN_STYLE=Manual 'CODE_SIGN_IDENTITY=-' CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= \
  test
```

## File Structure

Create:

- `app/AudioSub/Features/Recording/CaptionTiming.swift` — константы миллисекунд
- `app/AudioSub/Features/Recording/CaptionClock.swift` — монотонные часы, в тестах фейковые
- `app/AudioSub/Features/Recording/CaptionEvent.swift` — `CaptionSource`, `CaptionEvent`
- `app/AudioSub/Features/Recording/CaptionReducer.swift` — гипотезы и финалы
- `app/AudioSub/Features/Recording/CaptionRegions.swift` — активность, доли, интерполяция геометрии
- `app/AudioSub/Features/Recording/CaptionLayout.swift` — перенос, ёмкость, идентичность рядов
- `app/AudioSub/Features/Recording/CaptionMotion.swift` — кадры текста и областей
- `app/AudioSub/Infrastructure/AudioCapture/MicrophoneAudioSource.swift` — PCM микрофона
- `app/AudioSubTests/CaptionReducerTests.swift`
- `app/AudioSubTests/CaptionRegionsTests.swift`
- `app/AudioSubTests/CaptionLayoutTests.swift`
- `app/AudioSubTests/CaptionMotionTests.swift`
- `app/AudioSubTests/CaptionReplayTests.swift`
- `service/tests/test_source.py`
- `service/replay/caption_events.json` — фикстура без сети

Modify:

- `service/src/service/settings.py`, `service/tests/test_settings.py`, `service/API.md`, `README.md`
- `service/src/service/library/text.py`, `journal.py`, `index.py`, `service/tests/test_library.py`, `test_public_surface.py`
- `service/src/service/server.py`, `service/tests/test_stream.py`
- `app/AudioSub/Infrastructure/Transcription/SubtitleSocket.swift`
- `app/AudioSub/SubtitlePanel.swift`, `Features/Recording/LiveOverlay.swift`
- `app/AudioSub/Features/Settings/AppSettings.swift`, `SettingsView.swift`
- `app/AudioSub/Features/Dashboard/DashboardView.swift`
- `app/AudioSub/Features/Recording/RecordingCoordinator.swift`
- `app/AudioSub/AudioSubApp.swift`, `App/AppCompositionRoot.swift`, `Info.plist`
- `app/AudioSubTests/OverlayLayoutTests.swift`
- `app/AudioSub.xcodeproj/project.pbxproj`

---

### Task 1: Settings keys

**Files:**
- Modify: `service/src/service/settings.py`
- Modify: `service/tests/test_settings.py`
- Modify: `service/API.md`
- Modify: `app/AudioSub/Features/Settings/AppSettings.swift`

**Interfaces:**
- Consumes: текущие `defaults()`, `_field`, `SettingsDocument`
- Produces: ключи `microphone_enabled`, `subtitle_sys_color`, `subtitle_mic_color`, `subtitle_background`, `subtitle_collapse_s`, `subtitle_autohide`, `subtitle_autohide_s`, `subtitle_text_opacity`. Диапазоны: шрифт 18–50, строки 1–6, collapse/autohide 1–30. Старый файл с шрифтом 22 остаётся 22.

- [ ] **Step 1: Write the failing test**

В `service/tests/test_settings.py`:

```python
def test_caption_defaults_and_microphone_off(tmp_path):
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
```

Импортировать `ServiceError` внутри теста, как в `test_pause_and_partial_interval_stay_in_range`.

- [ ] **Step 2: Run test to verify it fails**

Run: `cd service && uv run pytest tests/test_settings.py::test_caption_defaults_and_microphone_off -v`

Expected: FAIL, `microphone_enabled` отсутствует или `subtitle_font_size == 22`.

- [ ] **Step 3: Write minimal implementation**

В `defaults()` заменить визуальные дефолты и добавить ключи:

```python
        "subtitle_font_size": 30,
        "subtitle_opacity": 0.78,
        "subtitle_lines": 2,
        "subtitle_width": 50,
        "subtitle_fit": False,
        "subtitle_sys_color": "#FFFFFF",
        "subtitle_mic_color": "#9FE8C7",
        "subtitle_background": "#000000",
        "subtitle_collapse_s": 6,
        "subtitle_autohide": False,
        "subtitle_autohide_s": 4,
        "subtitle_text_opacity": 1.0,
        "microphone_enabled": False,
```

В `_field`:

- `subtitle_font_size`: clamp `min(50, max(18, round(number)))`
- `subtitle_lines`: `value in (1, 2, 3, 4, 5, 6)`
- `microphone_enabled` и `subtitle_autohide`: bool, добавить в существующий кортеж bool-ключей
- цвета: строка `#` + 6 hex
- `subtitle_collapse_s` / `subtitle_autohide_s`: int 1–30
- `subtitle_text_opacity`: число 0–1

`subtitle_width` и `subtitle_fit` оставить в документе, чтобы старый файл читался.

В `SettingsDocument` добавить те же поля и `CodingKeys`. В `decode` не затирать отсутствующие новые ключи дефолтами спеки через старые 22/0.7: если ключа нет, `JSONDecoder` возьмёт значение свойства. Выставить свойствам новые дефолты. `normalizeOverlay`: шрифт 18–50, строки 1–6, collapse/autohide 1–30, opacity 0–1.

Обновить `service/API.md`: новый JSON `/settings` и диапазоны.

- [ ] **Step 4: Run tests**

Run: `cd service && uv run pytest tests/test_settings.py -v`

Expected: PASS. Старые тесты паузы не ломаются.

- [ ] **Step 5: Commit**

Пропустить, пока пользователь не попросит коммит.

---

### Task 2: File marker and shared session

**Files:**
- Modify: `service/src/service/library/text.py`
- Modify: `service/src/service/library/journal.py`
- Modify: `service/src/service/index.py`
- Modify: `service/tests/test_library.py`
- Modify: `service/tests/test_public_surface.py`

**Interfaces:**
- Consumes: `_parse_phrase`, `phrase_lines`, `srt_cues`, `Journal.begin_session`, `append_phrase`, `end_session`
- Produces:
  - `split_source(body: str) -> tuple[str, str]` — `("{mic} текст")` → `("mic", "текст")`, иначе `("sys", body)`
  - `phrase_lines` возвращает текст без `{mic}`
  - `phrase_records(text, started) -> list[tuple[datetime, str, str]]` — момент, текст, source
  - `srt_cues` снимает `{mic} ` с тела
  - `Journal.live_session_id() -> str | None`
  - `Journal.attach_session(session_id: str) -> str`
  - `append_phrase(..., source: str = "sys")`
  - колонка `phrases.source TEXT NOT NULL DEFAULT 'sys'`
  - HTTP `GET /sessions/{id}` по-прежнему отдаёт `text` без пометки

- [ ] **Step 1: Write the failing test**

```python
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
```

`paths` уже есть в `test_library.py`.

- [ ] **Step 2: Run test to verify it fails**

Run: `cd service && uv run pytest tests/test_library.py::test_mic_marker_is_stored_but_stripped_from_text -v`

Expected: FAIL, нет `split_source` / `source=`.

- [ ] **Step 3: Write minimal implementation**

`text.py`:

```python
def split_source(body: str) -> tuple[str, str]:
    if body.startswith("{mic} "):
        return "mic", body[6:]
    if body == "{mic}":
        return "mic", ""
    return "sys", body
```

В `_parse_phrase` после `body = line[11:].strip()` вернуть уже очищенный текст: `source, body = split_source(body)` и если `not body: return None`. `phrase_records` повторяет цикл `phrase_lines`, но кладёт source. `srt_cues` после сборки `body` вызывает `split_source` и кладёт только текст.

`journal.py`:

- В `_SCHEMA` у `phrases` добавить `source TEXT NOT NULL DEFAULT 'sys'`.
- В `_ensure` после `executescript`: если `source` нет в `PRAGMA table_info(phrases)`, выполнить `ALTER TABLE phrases ADD COLUMN source TEXT NOT NULL DEFAULT 'sys'`. Кэш пересобираемый, но ALTER сохраняет живую базу.
- `live_session_id`: если ровно один ключ в `_active` или `_deferred`, вернуть его; иначе `None`.
- `attach_session`: тот же `_materialize` / increment `_active`, без нового id.
- `append_phrase(..., source: str = "sys")`: для md/txt писать `{mic} ` перед телом только при `source == "mic"`; для srt то же в теле блока. INSERT включает `source`.
- `_sync_one`: брать `phrase_records` / srt с source и писать колонку.

`index.py` и `test_public_surface.py`: реэкспорт `split_source` не обязателен. Если `phrase_records` импортируют тесты из `service.index`, добавить реэкспорт.

Существующий `test_rebuild_drops_subsecond_fields` должен остаться зелёным: старая строка без `{mic}` читается как sys.

- [ ] **Step 4: Run tests**

Run: `cd service && uv run pytest tests/test_library.py tests/test_public_surface.py -v`

Expected: PASS.

- [ ] **Step 5: Commit**

Пропустить, пока пользователь не попросит коммит.

---

### Task 3: Socket source stamp

**Files:**
- Modify: `service/src/service/server.py`
- Modify: `service/tests/test_stream.py`
- Create: `service/tests/test_source.py`
- Modify: `service/API.md`
- Modify: `README.md` раздел протокола WebSocket

**Interfaces:**
- Consumes: `connection.request.path`, `Journal.live_session_id`, `attach_session`, `append_phrase(..., source=)`
- Produces: каждый JSON-кадр содержит `"source": "sys"|"mic"`. Функция `channel_from_path(path: str) -> str`. Debug WAV микрофона: если задан `AUDIOSUB_DEBUG_WAV`, канал `mic` пишет тот же путь с суффиксом `-mic` перед расширением (`/tmp/audiosub-live.wav` → `/tmp/audiosub-live-mic.wav`).

- [ ] **Step 1: Write the failing test**

`service/tests/test_source.py`:

```python
import asyncio
import json

from websockets.asyncio.client import connect

from service import server
# helpers frames/pcm/loudness_vad скопировать в этот файл из test_stream.py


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
        return sys_final, mic_final, journal

    sys_final, mic_final, journal = asyncio.run(scenario())
    assert sys_final["source"] == "sys"
    assert mic_final["source"] == "mic"
    sessions = journal.sessions()
    assert len(sessions) == 1
    texts = [item["text"] for item in journal.session(sessions[0]["id"])["phrases"]]
    assert texts == ["одна фраза", "одна фраза"]
```

Скопировать `frames`, `pcm`, `loudness_vad` в `test_source.py`, не импортировать из `test_stream`. Обновить `test_server_sends_phrases_as_json`: `assert set(finals[0]) == {"id", "start", "end", "text", "source"}` и `finals[0]["source"] == "sys"`.

- [ ] **Step 2: Run test to verify it fails**

Run: `cd service && uv run pytest tests/test_source.py tests/test_stream.py::test_server_sends_phrases_as_json -v`

Expected: FAIL, нет `channel_from_path` или нет поля `source`.

- [ ] **Step 3: Write minimal implementation**

```python
from urllib.parse import parse_qs, urlparse

def channel_from_path(path: str) -> str:
    query = parse_qs(urlparse(path).query)
    values = query.get("source", [])
    if values and values[0] == "mic":
        return "mic"
    return "sys"
```

В `handler`: `source = channel_from_path(connection.request.path if connection.request else "/")`. Передать `source` в `_serve_connection`.

В `_serve_connection`: если `journal.live_session_id()` не `None`, вызвать `attach_session`, иначе `begin_session`. `_debug_wav` принимает source и для `mic` меняет имя файла.

В `_send_transcripts` добавить аргумент `source` и в оба `payload` поле `"source": source`. В `append_phrase` передать `source=source`.

Сигнатуру `run(..., journal=)` уже принимает journal — тесты `test_settings` это используют через HTTP; для `server.run` проверить существующие kwargs и передать journal.

- [ ] **Step 4: Run tests**

Run: `cd service && uv run pytest tests/test_source.py tests/test_stream.py -v`

Expected: PASS.

- [ ] **Step 5: Commit**

Пропустить, пока пользователь не попросит коммит.

---

### Task 4: Swift event decode

**Files:**
- Modify: `app/AudioSub/Infrastructure/Transcription/SubtitleSocket.swift`
- Create: `app/AudioSub/Features/Recording/CaptionEvent.swift`
- Modify: `app/AudioSub.xcodeproj/project.pbxproj`

**Interfaces:**
- Consumes: JSON сервиса
- Produces:

```swift
enum CaptionSource: String, Sendable, Equatable {
    case sys, mic
}

struct Subtitle: Decodable, Equatable {
    var id: Int
    var start: Double
    var end: Double
    var text: String
    var partial: Bool
    var source: CaptionSource
}
```

Нет `source` или неизвестное значение → `.sys`. `SubtitleSocket.init` принимает `source: CaptionSource` и открывает `ws://127.0.0.1:\(port)` либо тот же URL с `?source=mic`.

- [ ] **Step 1: Write the failing test**

Create `app/AudioSubTests/CaptionDecodeTests.swift`:

```swift
import XCTest
@testable import AudioSub

final class CaptionDecodeTests: XCTestCase {
    func testMissingSourceIsSysAndMicQueryIsPreserved() throws {
        let missing = try JSONDecoder().decode(
            Subtitle.self,
            from: Data(#"{"id":1,"start":0.1,"end":0.2,"text":"привет","partial":true}"#.utf8)
        )
        XCTAssertEqual(missing.source, .sys)
        XCTAssertEqual(missing.text, "привет")
        let mic = try JSONDecoder().decode(
            Subtitle.self,
            from: Data(#"{"id":1,"start":0.1,"end":0.2,"text":"да","source":"mic"}"#.utf8)
        )
        XCTAssertEqual(mic.source, .mic)
        XCTAssertFalse(mic.partial)
    }
}
```

Добавить файл в pbxproj: fileRef `A100000000000000000000B0`, build file `A100000000000000000000B1`, группа AudioSubTests, Sources теста. `CaptionEvent.swift`: fileRef `A100000000000000000000B2`, build `A100000000000000000000B3`, группа Recording, Sources приложения.

- [ ] **Step 2: Run test to verify it fails**

Run: команда `xcodebuild ... test` из Global Constraints.

Expected: FAIL, `Subtitle` не имеет `source`.

- [ ] **Step 3: Write minimal implementation**

`CaptionEvent.swift` содержит `CaptionSource`. `Subtitle.init(from:)` читает `source` через `decodeIfPresent(String.self)` и ставит `.mic` только для `"mic"`.

`SubtitleSocket`:

```swift
let urlText = source == .mic
    ? "ws://127.0.0.1:\(port)?source=mic"
    : "ws://127.0.0.1:\(port)"
```

Все текущие вызовы `SubtitleSocket(...)` дополнить `source: .sys` до Task 10.

- [ ] **Step 4: Run tests**

Expected: `CaptionDecodeTests` PASS, старые тесты PASS.

- [ ] **Step 5: Commit**

Пропустить.

---

### Task 5: Hypothesis reducer

**Files:**
- Create: `app/AudioSub/Features/Recording/CaptionReducer.swift`
- Create: `app/AudioSubTests/CaptionReducerTests.swift`
- Modify: `project.pbxproj` (`B4`/`B5` reducer, `B6`/`B7` tests)

**Interfaces:**
- Consumes: `CaptionSource`, `Subtitle`
- Produces:

```swift
struct CaptionPhrase: Equatable, Sendable {
    var source: CaptionSource
    var id: Int
    var text: String
}

struct CaptionChannelState: Equatable, Sendable {
    var committed: [CaptionPhrase]
    var draftID: Int?
    var draft: String
}

struct CaptionReducer: Sendable {
    var session: Int
    private(set) var sys: CaptionChannelState
    private(set) var mic: CaptionChannelState
    mutating func begin(session: Int)
    mutating func apply(_ subtitle: Subtitle, session: Int) -> Bool
    func visibleText(for source: CaptionSource) -> String
}
```

`apply` возвращает `false` для чужой сессии, повтора финала и поздней гипотезы закрытого id. Пробелы `text` не обрезать. `visibleText` склеивает committed и draft одним пробелом только если стык иначе даст двойной пробел; края гипотезы сохраняются.

- [ ] **Step 1: Write the failing test**

```swift
import XCTest
@testable import AudioSub

final class CaptionReducerTests: XCTestCase {
    func testHypothesisFinalDuplicateRepeatAndTwoSources() {
        var reducer = CaptionReducer(session: 1)
        reducer.begin(session: 1)
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.2, text: "good", partial: true, source: .sys), session: 1))
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.4, text: "good mor", partial: true, source: .sys), session: 1))
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.6, text: "good morning", partial: true, source: .sys), session: 1))
        XCTAssertEqual(reducer.visibleText(for: .sys), "good morning")
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.8, text: "Good morning.", partial: false, source: .sys), session: 1))
        XCTAssertEqual(reducer.sys.committed.map(\.text), ["Good morning."])
        XCTAssertEqual(reducer.sys.draft, "")
        XCTAssertFalse(reducer.apply(Subtitle(id: 1, start: 0, end: 0.8, text: "Good morning.", partial: false, source: .sys), session: 1))
        XCTAssertTrue(reducer.apply(Subtitle(id: 2, start: 1, end: 1.2, text: "Good morning.", partial: false, source: .sys), session: 1))
        XCTAssertEqual(reducer.sys.committed.map(\.text), ["Good morning.", "Good morning."])
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.3, text: "Good morning.", partial: false, source: .mic), session: 1))
        XCTAssertEqual(reducer.visibleText(for: .mic), "Good morning.")
        XCTAssertFalse(reducer.apply(Subtitle(id: 1, start: 0, end: 0.3, text: "late", partial: true, source: .sys), session: 1))
        XCTAssertFalse(reducer.apply(Subtitle(id: 3, start: 2, end: 2.1, text: "чужое", partial: true, source: .sys), session: 2))
        reducer.begin(session: 2)
        XCTAssertEqual(reducer.visibleText(for: .sys), "")
        XCTAssertFalse(reducer.apply(Subtitle(id: 9, start: 0, end: 0.1, text: "старое", partial: false, source: .sys), session: 1))
    }

    func testEmptyFinalClearsDraftAndKeepsSpaces() {
        var reducer = CaptionReducer(session: 1)
        reducer.begin(session: 1)
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.2, text: " хвост", partial: true, source: .sys), session: 1))
        XCTAssertEqual(reducer.sys.draft, " хвост")
        XCTAssertTrue(reducer.apply(Subtitle(id: 1, start: 0, end: 0.3, text: "", partial: true, source: .sys), session: 1))
        XCTAssertEqual(reducer.sys.draft, "")
        XCTAssertTrue(reducer.sys.committed.isEmpty)
    }
}
```

Добавить memberwise init `Subtitle` в том же файле модели, если его ещё нет: `Subtitle` сейчас только `Decodable`.

- [ ] **Step 2: Run test to verify it fails**

Expected: FAIL, нет `CaptionReducer`.

- [ ] **Step 3: Write minimal implementation**

Хранить `closedIDs: Set<Int>` на канал. Partial с новым id закрывает предыдущий draft только если предыдущий уже финализирован; если пришёл больший id без финала, предыдущий draft не выдумывать в committed — спека: скачок не создаёт пропущенный текст. Практика текущего сервиса: финал всегда приходит. Если новый partial id больше открытого, сбросить draft без записи в committed и открыть новый id.

Пустой partial очищает draft, `draftID` оставить до финала или нового непустого partial того же id.

- [ ] **Step 4: Run tests**

Expected: PASS.

- [ ] **Step 5: Commit**

Пропустить.

---

### Task 6: Regions and activity

**Files:**
- Create: `CaptionTiming.swift`, `CaptionClock.swift`, `CaptionRegions.swift`
- Create: `CaptionRegionsTests.swift`
- Modify: `project.pbxproj` (`B8`–`BF`)

**Interfaces:**

```swift
enum CaptionTiming {
    static let coalesceMs = 60
    static let firstAppearMs = 90
    static let sameLineMs = 100
    static let lineChangeMs = 200
    static let regionMs = 480
    static let activityTickMs = 125
    static let collapseMsDefault = 6_000
    static let pageHoldMs = 1_350
    static let autoHideWaitMs = 4_000
    static let autoHideFadeMs = 320
}

protocol CaptionClock: Sendable {
    func nowMs() -> Int
}

struct ManualCaptionClock: CaptionClock {
    var ms: Int
    func nowMs() -> Int { ms }
}

struct CaptionRegionState: Equatable {
    var share: Double
    var sysRows: Double
    var micRows: Double
    var columns: Bool
}

enum CaptionRegions {
    static func capacity(availableHeight: CGFloat, lineHeight: CGFloat, inset: CGFloat, automaticLimit: Int, manual: Bool) -> Int
    static func settledRows(capacity: Int) -> (sys: Int, mic: Int)
    static func geometry(capacity: Int, share: Double) -> CaptionRegionState
    static func interpolatedShare(from: Double, to: Double, elapsedMs: Int, durationMs: Int, reduceMotion: Bool) -> Double
}

final class CaptionActivity {
    var collapseMs: Int
    func note(source: CaptionSource, text: String, at ms: Int)
    func snapshot(at ms: Int, microphoneEnabled: Bool) -> (sys: Bool, mic: Bool, targetShare: Double)
}
```

Формула спеки: `U = ceil(N/2)`, для `s <= 0.5` высота sys = `2*s*U`, иначе `U + (2*s - 1)*(N - U)`. `N == 1` → `columns = true`, интерполяция ширины через тот же `share`.

`note` игнорирует пустой/пробельный текст. Цель: только sys → 1, только mic → 0, оба → 0.5, оба молчат → сохранить предыдущую цель, микрофон выключен → 1.

- [ ] **Step 1: Write the failing test**

```swift
func testSettledRowsAndTimeline() {
    XCTAssertEqual(CaptionRegions.settledRows(capacity: 1).sys, 1)
    XCTAssertEqual(CaptionRegions.settledRows(capacity: 4).sys, 2)
    XCTAssertEqual(CaptionRegions.settledRows(capacity: 4).mic, 2)
    XCTAssertEqual(CaptionRegions.settledRows(capacity: 5).sys, 3)
    XCTAssertEqual(CaptionRegions.settledRows(capacity: 5).mic, 2)
    XCTAssertEqual(CaptionRegions.settledRows(capacity: 6).sys, 3)
    XCTAssertEqual(CaptionRegions.geometry(capacity: 1, share: 0.5).columns, true)
    XCTAssertEqual(CaptionRegions.capacity(availableHeight: 16 * 4 + 32, lineHeight: 16, inset: 16, automaticLimit: 2, manual: false), 2)
    XCTAssertEqual(CaptionRegions.capacity(availableHeight: 16 * 4 + 32, lineHeight: 16, inset: 16, automaticLimit: 2, manual: true), 4)

    let activity = CaptionActivity(collapseMs: 6_000)
    activity.note(source: .sys, text: "раз", at: 0)
    XCTAssertEqual(activity.snapshot(at: 0, microphoneEnabled: true).targetShare, 1)
    activity.note(source: .mic, text: "два", at: 800)
    XCTAssertEqual(activity.snapshot(at: 1_280, microphoneEnabled: true).targetShare, 0.5)
    activity.note(source: .sys, text: "три", at: 5_900)
    XCTAssertTrue(activity.snapshot(at: 6_799, microphoneEnabled: true).mic)
    XCTAssertFalse(activity.snapshot(at: 6_800, microphoneEnabled: true).mic)
    activity.note(source: .mic, text: "четыре", at: 6_900)
    XCTAssertEqual(activity.snapshot(at: 6_900, microphoneEnabled: true).targetShare, 0.5)
    activity.note(source: .sys, text: "   ", at: 7_000)
    XCTAssertEqual(CaptionRegions.interpolatedShare(from: 1, to: 0.5, elapsedMs: 240, durationMs: 480, reduceMotion: false), 0.75, accuracy: 0.02)
    XCTAssertEqual(CaptionRegions.interpolatedShare(from: 1, to: 0.5, elapsedMs: 10, durationMs: 480, reduceMotion: true), 0.5)
}
```

Добавить отдельные тесты: оба молчат после 6800 держат последний share; mic first → target 0; collapse 1000 и 30000; microphoneEnabled false всегда share 1.

Cubic ease-in-out: `t = elapsed/duration`, `e = t < 0.5 ? 4*t*t*t : 1 - pow(-2*t+2, 3)/2`. На 240/480 `e = 0.5`, share = 0.75.

- [ ] **Step 2: Run to verify fail**

- [ ] **Step 3: Implement formulas exactly as above**

`capacity`: `usable = availableHeight - inset * 2`, `rows = max(1, Int(floor(usable / lineHeight)))`, в авторежиме `min(rows, automaticLimit)`.

- [ ] **Step 4: Run tests** Expected PASS.

- [ ] **Step 5: Commit** Пропустить.

---

### Task 7: Layout

**Files:**
- Create: `CaptionLayout.swift`, `CaptionLayoutTests.swift`
- Modify: `SubtitlePanel.swift` only if `SubtitleLines` нужно оставить для старого превью до Task 11
- Modify: `OverlayLayoutTests.swift` после смены диапазона шрифта
- pbxproj `C0`–`C3`

**Interfaces:**

```swift
struct CaptionRunID: Hashable, Sendable {
    var source: CaptionSource
    var phraseID: Int
    var row: Int
}

struct CaptionRow: Equatable {
    var id: CaptionRunID
    var text: String
    var latest: Bool
}

enum CaptionLayout {
    static let inset: CGFloat = 16
    static func font(of size: CGFloat) -> NSFont
    static func lineHeight(for font: NSFont) -> CGFloat
    static func wrap(text: String, font: NSFont, width: CGFloat) -> [String]
    static func visibleRows(text: String, source: CaptionSource, phraseID: Int, font: NSFont, width: CGFloat, limit: Int) -> [CaptionRow]
}
```

Шрифт: `NSFont.systemFont(ofSize:weight: .bold)`. Перенос по `NSString.size` / измеренной ширине. Русские предлоги `в`, `на`, `с`, `к`, `о`, `у`, `и`, `а` не оставлять в конце строки, если следующее слово влезает вместе с предлогом на новую строку. Длинное слово режется по графемам. Шире окно — меньше рядов.

- [ ] **Step 1: Write the failing test**

Проверить: узкая ширина переносит; широкая вмещает больше слов; `"смотри в городе"` на узкой ширине не даёт строку, кончающуюся на `"в"`, если `"в городе"` целиком влезает на следующую; эмодзи не ломается посередине; `visibleRows` отдаёт хвост длиной `limit`; идентичность ряда содержит source и phraseID.

- [ ] **Step 2–4:** red, implement wrap, green.

Обновить `OverlayLayoutTests` под новый диапазон, если они ещё компилируются через `SubtitleLines`. Пока `SubtitleLines` жив, старые тесты не ломать. `CaptionLayout` — отдельный тип.

- [ ] **Step 5:** Commit пропустить.

---

### Task 8: Motion frames

**Files:**
- Create: `CaptionMotion.swift`, `CaptionMotionTests.swift`
- pbxproj `C4`–`C7`

**Interfaces:**

```swift
struct CaptionFrame: Equatable {
    var rows: [CaptionRow]
    var opacity: [CaptionRunID: Double]
    var offsetY: [CaptionRunID: CGFloat]
    var blank: Bool
}

enum CaptionMotion {
    static func firstAppear(rows: [CaptionRow], elapsedMs: Int, reduceMotion: Bool) -> CaptionFrame
    static func sameLine(previous: [CaptionRow], next: [CaptionRow], elapsedMs: Int, reduceMotion: Bool) -> CaptionFrame
    static func rollover(previous: [CaptionRow], next: [CaptionRow], lineHeight: CGFloat, elapsedMs: Int, reduceMotion: Bool) -> CaptionFrame
    static func replaceSingleLine(previous: CaptionRow?, next: CaptionRow, elapsedMs: Int, reduceMotion: Bool) -> CaptionFrame
}
```

Правила: после первого появления нет `blank == true`; на той же строке старые id opacity 1; rollover сдвигает retained на `inserted * lineHeight`, outgoing opacity падает, incoming opacity растёт, newest 1, older после конца 0.8; single-line midpoint opacity обеих строк не 1 одновременно и сумма видимости > 0; reduceMotion сразу конечный кадр; partial→final с тем же текстом рядов не меняет offset.

- [ ] **Step 1: тест кадров 0/25/50/75/100 для first, sameLine, rollover, replace**

- [ ] **Step 2–4:** red / implement / green

- [ ] **Step 5:** Commit пропустить.

---

### Task 9: Panel chrome and overlay session

**Files:**
- Modify: `app/AudioSub/SubtitlePanel.swift`
- Modify: `app/AudioSub/Features/Recording/LiveOverlay.swift`
- Modify: `app/AudioSub/AudioSubApp.swift` `received`
- Modify: `CaptionTiming` consumers

**Interfaces:**
- Consumes: reducer, regions, layout, motion, settings
- Produces:

```swift
@MainActor
final class LiveOverlay {
    func apply(_ settings: SettingsDocument)
    func show()
    func hide()
    func setVisible(_ visible: Bool)
    var isVisible: Bool
    func apply(_ subtitle: Subtitle, session: Int)
    func begin(session: Int)
}
```

`CaptureModel.received` больше не вызывает `showPartial`/`append`. Он вызывает `overlay.apply(subtitle, session: connection)`.

Панель: тот же `NSPanel` style. Рисование двух областей по `CaptionRegionState`. Hover показывает pin (`pin` / `pin.fill`) и close (`xmark`). Кнопки: `setAccessibilityLabel("Закрепить субтитры")` и `setAccessibilityLabel("Скрыть субтитры")`, плюс `NSAccessibilityButton`. Close вызывает `hide` без остановки записи. Pin включён по умолчанию: уровень `.statusBar`. Выключенный pin ставит `.floating`. Уровни выше `.statusBar` не использовать.

Авторазмер: ширина 50% экрана как стартовая, высота по строкам. Drag края/угла включает `manualSize`. Frame, pin, manual flag писать в `UserDefaults` ключи `caption.frame`, `caption.pinned`, `caption.manual`. Restore clamp в `visibleFrame` текущего экрана.

`LiveOverlay` методы паузы для тестов: `pause()` один раз сбрасывает черновики, замораживает `CaptionActivity`, оставляет текст; `resume()` не запускает просроченные таймеры пачкой. Отдельной кнопки паузы в UI нет.

Автоскрытие: если `subtitle_autohide`, после 4 с тишины fade 320 мс. Новая непустая гипотеза сразу отменяет fade. Непоказанные страницы длинного финала не прячутся.

Таймер активности 125 мс — один `Timer` на main. Кадры движения считает тот же owner по `CaptionClock`. Teardown инвалидирует таймер.

Пока Task 11 не готов, `SubtitlePreview` может остаться на старом `SubtitleOverlayView`. Не удалять `SubtitleLines`, пока превью не переведено.

- [ ] **Step 1: Write the failing test**

В `CaptionReplayTests`: гипотеза sys не содержит `{mic}`; `pause()` очищает draft и сохраняет committed; после `resume()` нет скачка share. Снимок `NSView`: непустой текст после first appear даёт не полностью прозрачный bitmap.

- [ ] **Step 2: Run test to verify it fails**

Run: `xcodebuild ... test` из Global Constraints. Expected: FAIL, нет `pause()` / новой панели.

- [ ] **Step 3: Write minimal implementation**

Собрать панель и `LiveOverlay` по интерфейсу выше. `received` перевести на `overlay.apply`.

- [ ] **Step 4: Run tests**

Run: `xcodebuild ... test`. Expected: PASS.

- [ ] **Step 5:** Commit пропустить.

Ручная проверка после задачи: запись без микрофона показывает один канал, крестик прячет окно.

---

### Task 10: Microphone capture and two sockets

**Files:**
- Create: `MicrophoneAudioSource.swift` (`C8`/`C9`)
- Modify: `Info.plist` — `NSMicrophoneUsageDescription`
- Modify: `RecordingCoordinator.swift`, `AppCompositionRoot.swift`, `AudioSubApp.swift`
- Modify: `AudioSource.swift` — ошибка `microphoneDenied`

**Interfaces:**

```swift
final class MicrophoneAudioSource: Sendable {
    func startStreaming(
        onChunk: @escaping @Sendable (Data) -> Void,
        onStop: @escaping @Sendable (Error) -> Void
    ) async throws
    func stopStreaming() async
}
```

Старт: `AVAudioApplication.requestRecordPermission()`. Отказ → throw `microphoneDenied`, координатор пишет ошибку в модель и продолжает sys.

Граф: `AVAudioEngine`, `inputNode`, `AVAudioSinkNode { timestamp, frameCount, inputData in ... return noErr }`, `engine.attach(sink)`, `engine.connect(engine.inputNode, to: sink, format: engine.inputNode.outputFormat(forBus: 0))`, `try engine.start()`. В блоке только копировать байты; конвертация в 16 кГц mono s16le через `AVAudioConverter(from:to:)` на очереди `app.audiosub.mic`, не в real-time block. Целевой формат: `AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)`.

Координатор: второй `AudioRelay` + `SubtitleSocket(source: .mic)` только если `settings.value.microphoneEnabled`. Обрыв mic не вызывает `serviceFailed` для sys. Перезапуск sys заново открывает mic, если он был включён. Стоп закрывает оба.

Показ субтитров с дашборда не вызывает `requestRecordPermission`.

- [ ] **Step 1:** тест координатора без железа нельзя честно прогнать микрофон. Добавить `CaptionDecodeTests` уже есть. Добавить unit: `MicrophonePermission.shouldRequest(showingCaptions: true, startingRecord: false, microphoneEnabled: true) == false` и `shouldRequest(showingCaptions: false, startingRecord: true, microphoneEnabled: true) == true`. Функция в `MicrophoneAudioSource.swift`.

- [ ] **Step 2–4:** реализовать, `xcodebuild test`, `uv run pytest`.

- [ ] **Step 5:** Commit пропустить.

Руками: включить микрофон в настройках, старт записи, системный запрос доступа.

---

### Task 11: Settings UI and dashboard icons

**Files:**
- Modify: `SettingsView.swift`, `DashboardView.swift`, `SubtitlePanel.swift` preview
- Modify: `README.md` раздел окна субтитров

**Interfaces:**
- Превью использует тот же `CaptionLayout` и цвета каналов.
- Контролы: Toggle «Использовать микрофон»; слайдер шрифта 18–50; строки 1–6; цвета; collapse 1–30; autohide toggle + 1–30; reset цветов/фона.
- Убрать из UI ширину в процентах и подгонку шрифта. Ключи в JSON можно оставить.
- Дашборд: две icon-only кнопки `captions.bubble` и `slider.horizontal.3`. Первая переключает видимость панели и не стартует запись. Вторая открывает настройки. `requestedSection = "settings"` уже есть у модели — использовать его.

- [ ] **Step 1:** UI без отдельного XCTest. После правки собрать приложение.

- [ ] **Step 2:** `xcodebuild ... build` из README.

- [ ] **Step 3:** Commit пропустить.

---

### Task 12: Replay, docs, verification

**Files:**
- Create: `service/replay/caption_events.json`
- Create: `app/AudioSubTests/CaptionReplayTests.swift` если ещё не создан
- Modify: `README.md`, `service/API.md`

Фикстура — JSON массив событий `{session, source, id, partial, text, at_ms}` с шагом 160/320/640, пачкой быстрее 60 мс, двумя каналами, правкой гипотезы и длинным финалом. Тест прогоняет reducer+regions+layout+motion на `ManualCaptionClock`, проверяет отсутствие пустого кадра после первого текста, рост очереди страниц ограничен 8, все committed слова остаются в reducer.

Замер в том же тесте, без текста речи в логе:
- `caption_ui_latency_ms` — от `apply` до первого непустого кадра, часы `ContinuousClock`;
- `caption_frame_ms_p95` — интервалы между кадрами replay;
- `caption_queue_peak` — максимум страниц в очереди показа;
- `caption_rss_peak_bytes` — `task_info` / `mach_task_basic_info.resident_size` до и после replay.
Печатать четыре строки `ключ=число`. Задержку распознавания этот тест не меряет: фикстура уже готовые события.

- [ ] **Step 1:** написать replay-тест и фикстуру.

- [ ] **Step 2:** `cd service && uv run pytest` и `xcodebuild test`.

- [ ] **Step 3:** обновить README: микрофон, `{mic}` в файле, новые настройки, ручная проверка.

- [ ] **Step 4:** если GUI доступен, руками пройти сценарий спеки. Если нет — в отчёте явно написать, что Spaces, полный экран, мониторы и живой микрофон не проверялись.

- [ ] **Step 5:** Commit пропустить.

## Spec coverage

- Настройки и микрофон default off: Task 1, 11
- `{mic}` и общая сессия: Task 2, 3
- `source` и два сокета: Task 3, 4, 10
- Редьюсер гипотез: Task 5
- Области и тайминги: Task 6, 8
- Раскладка и антимерцание: Task 7, 8, 9
- Окно pin/close/resize, VoiceOver, pause freeze, auto-hide: Task 9
- Отказ микрофона не валит sys: Task 10
- Replay и ручная проверка: Task 12
- Дельты `"при"+"вет "`: адаптер дельт не делается, сервис шлёт гипотезы; Task 5 покрывает гипотезы. Если появится delta-поле, отдельная задача не входит в этот план.

## Type names used later

`CaptionSource`, `Subtitle.source`, `CaptionReducer`, `CaptionActivity`, `CaptionRegions`, `CaptionLayout`, `CaptionMotion`, `CaptionTiming`, `LiveOverlay.apply(_:session:)`, `MicrophoneAudioSource`, `Journal.live_session_id`, `Journal.attach_session`, `channel_from_path`.
