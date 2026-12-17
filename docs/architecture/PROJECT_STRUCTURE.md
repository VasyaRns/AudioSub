# Структура проекта

Целевое дерево из постановки сопоставлено с планом этапа 0. Пустые папки не создаются. Файл переезжает в том этапе, где у него меняется ответственность или когда каталог уже оправдан соседним кодом. Фактическое дерево на 17 декабря 2026 — в разделе «Как есть» и в `FINAL_REPORT.md`.

До этапа с подпапками новые Swift-файлы лежат в плоском `app/AudioSub/`, а `project.pbxproj` получает file ref. Подпапки и группы Xcode — отдельный коммит после зелёной сборки плоского разреза. `private` тип в другой файл не переносится: доступ придётся расширить, это уже не перенос.

## Как есть

```text
app/AudioSub/                 один таргет, 24 файла, 8511 строк
  App/AppCompositionRoot.swift
  Features/Recording/         RecordingPhase, RecordingCoordinator, LiveOverlay
  Features/Dashboard/         DashboardView
  Features/History/           HistoryView, HistoryStore, TranscriptEdits
  Features/Models/            ModelsView, ModelLibrary
  Features/Settings/          AppSettings, SettingsView
  DesignSystem/               Tokens.swift, Styles.swift
  Infrastructure/             AudioCapture, Transcription, Networking, Process, Installation
  плоские файлы               AudioSubApp, HistoryFormat, MatchSpans, TranscriptFile, SubtitlePanel
app/AudioSubTests/            таргет AudioSubTests, 4 файла, 532 строки
app/AudioSub.xcodeproj
app/Signing.xcconfig          Team ID и Apple Development
service/src/service/          library/, filters.py; hub.py и registry.py плоские
service/tests/                10 файлов, 2946 строк
service/pyproject.toml        uv_build, без списка модулей
service/API.md                контракт HTTP и WebSocket
.github/workflows/            pytest.yml, xcode.yml
docs/AUDIT.md docs/QA.md docs/PERF.md
```

`Info.plist` остаётся в `app/AudioSub/`. Путь `INFOPLIST_FILE` не двигаем.

## Куда что встанет

Колонка «Сейчас» — расположение на этапе 0. Колонка «Будет» — план. Куда файл уехал на самом деле, видно в дереве выше.

| Сейчас | Будет | Этап | Зачем |
| --- | --- | --- | --- |
| `AudioSubApp.swift`: `AudioSubApp`, `AppDelegate`, `PanelView` | `App/AudioSubApp.swift`, `App/AppDelegate.swift` | 5 для переноса UI, типы можно разрезать раньше плоско | Окно и меню. `PanelView` private и едет только вместе с файлом приложения |
| сборка зависимостей, сейчас `CaptureModel.init` | `App/AppCompositionRoot.swift` | 3 | Один инициализатор, не контейнер |
| константы Team/портов не выделяем | `App/AppConfiguration.swift` не создавать заранее | — | Им нечего содержать сверх `Signing.xcconfig` и `Info.plist` |
| `enum Phase`, `ModelStatus` | `Features/Recording/Domain/Phase.swift` | 2 | Таблица переходов. Имя типа можно оставить `Phase` |
| `CaptureModel.start/stop/quit` | `Features/Recording/RecordingCoordinator.swift` | 2 | Сценарий без ScreenCaptureKit внутри |
| панель меню-бара | `Features/Recording/Presentation/` | 5 | После того как координатор стабилен |
| `ScreenCaptureAudioSource.swift`, `AudioSource.swift`, `WAVWriter.swift` | `Infrastructure/AudioCapture/` | 3 | Захват и PCM. Отдельный `AudioConverter.swift` не заводить |
| `SubtitleSocket`, `AudioRelay` | `Infrastructure/Transcription/` | 3 | Кадры и JSON. Имена классов можно сохранить |
| `ServiceAPI.swift` | `Infrastructure/Networking/APIClient.swift` или оставить имя `ServiceAPI` | 3 | HTTP. Переименование ради шаблона не нужно |
| `SubtitleServer`, кусок запуска в `CaptureModel` | `Infrastructure/Process/` | 3 | Жизненный цикл `serve` |
| `ServiceRunner.swift` | рядом с процессом | 3 | CLI моделей, не цикл записи |
| `Installer.swift` | `Infrastructure/Installation/` | 3 | Уже отдельный тип |
| `ModelsView.swift` | `Features/Settings` или `Features/Models` | 5 | Экран. Отдельный модуль Models в шаблоне не назван; класть к настройкам, пока нет второй точки входа |
| разрешение экрана | остаётся в `AudioSource.swift` | 3 | `PermissionManager` на одно обращение к `CGPreflightScreenCaptureAccess` не создавать |
| `AppSettings.swift`, `SettingsView.swift` | `Features/Settings/` | 3 логика, 5 вёрстка | Синглтон снимается в этапе 3 |
| `HistoryFormat.swift`, `HistoryView.swift`, `TranscriptFile.swift` | `Features/History/` | 2 для чистых функций, 5 для вьюх | `HistoryFormat` уже Domain по факту |
| `SubtitlePanel.swift`, `MatchSpans.swift` | `Platform/macOS/Windows` для панели, Domain для `SubtitleLines` и `MatchSpans` | 4–5 | `SubtitleLines` не зависит от окна и тестируется отдельно |
| `Palette`, стили кнопок | `DesignSystem/Tokens`, `Styles` | 5 | Только то, что уже повторяется |
| `Core/Extensions`, `Logging`, `Protocols` | не создавать | — | Общего логгера и пачки протоколов нет |
| `Features/Export` | не создавать | — | Экспорт сидит в читалке истории. Вынос — если появится второй вызывающий |
| `Resources/Assets.xcassets` | не создавать пустым | — | Каталога ассетов нет, иконки — SF Symbols |
| `Tests/UnitTests` | таргет `AudioSubTests` в `pbxproj` | 1 | Сначала существующие два файла |

`Persistence` отдельным слоем не заводим. Файлы сессий пишет Python. Swift пишет только правку заголовка (`TranscriptEdits`) и локальный `TranscriptFile` для пути папки. Источник правды по-прежнему `~/Documents/Subtitles`.

## Python

```text
service/
  pyproject.toml          оставить, requirements.txt не добавлять
  API.md                  не менять в этапах 1–6 без отдельного плана
  src/service/
    main.py               точка входа python -m service.main
    server.py             цикл сокета, пока фильтры не вынуты
    api.py                HTTP
    index.py              реэкспорт после разреза
    library/              этап 6: journal, text, health
    hub.py registry.py vad.py hypothesis.py polish.py words.py
    backends/             уже подпакет, трогать не нужно
    settings.py freshness.py debug.py gate.py ort.py errors.py build_id.py
  tests/                  pytest, без переезда в tests/unit ради симметрии
```

`src/api`, `src/application`, `src/domain` рядом с пакетом `service` не создавать: `uv_build` их в колесо не положит, а `python -m service.main` сломается.

Импорты, которые обязаны пережить этап 6:

- `from service.index import Journal, folder_path, database_path, parse_day, percentile, service_cpu_percent`
- `from service import server`
- `from service.api import create_app`
- `from service.hub import Hub, parse_url, disk_free`
- `from service.main import main`

Приватные имена `_ensure`, `_remember`, `_delete_session`, `_delete_all`, `_session_dict`, `_session_name`, `_header`, `_srt_stamp`, `_srt_block`, `_srt_offset`, `_require_id`, `_append_text`, `_fts_query`, `_parse_phrase`, `_word_count`, `_day_start`, `_disk_free`, `_usage` и константы `_WORD`, `_AUDIO_FRESH_S`, `_SCHEMA`, `_SESSION_SUFFIXES`, `_STAMP`, `_SRT_TIME` реэкспортируются явно, если уезжают из `index.py`.

## Сборка и установка

Не меняются этими этапами:

- схема `AudioSub`, конфигурации Debug и Release;
- фаза Bundle service: `pyproject.toml`, `uv.lock`, `.python-version`, каталог `src`;
- установка в `~/Library/Application Support/AudioSub` через `Installer`, не в подписанный бандл;
- `ENABLE_USER_SCRIPT_SANDBOXING = NO` у таргета, иначе фаза копирования не пишет в бандл;
- `ENABLE_APP_SANDBOX = NO`. Этап 7 флаг не включил: причины и шаги выпуска — в `docs/architecture/SIGNING.md`.
