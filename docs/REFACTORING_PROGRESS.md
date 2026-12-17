# AudioSub Refactoring Progress

Код приложения на этапе 0 не менялся. Отмечено только то, что уже сделано и проверено.

Рефакторинг ведётся в ветке `refactor/architecture`, не в `main`. Обратно в `main` не сливается, пока владелец отдельно не попросит.

Каждый этап — свой чат. Этапы 0 и 1 закрыты. Этап 2 сделан следом в ветке `refactor/architecture`. Внутри этапа независимые задачи отдаются субагентам.

## Этап 0. Анализ

- [x] Изучена структура Swift, Python, `pbxproj`, протокол, захват, процесс, установка, фаза записи, оверлей
- [x] Составлена карта зависимостей
- [x] Зафиксирован технический долг в `docs/architecture/PROJECT_AUDIT.md`
- [x] Подготовлена целевая архитектура `docs/architecture/TARGET_ARCHITECTURE.md`
- [x] Подготовлены структура и дорожная карта
- [x] План подтверждён владельцем

Статус: Completed

Ветка `refactor/architecture` создана от `main`. Документы этапа 0 закоммичены в неё (`dbdadd4`). В `main` не сливалось.

Проверки этого прохода (16 декабря 2026):

- `cd service && uv run pytest -q` — 150 passed, 1 warning, 2.79 с
- Swift `MatchSpans` и `OverlayLayout` через `swiftc` — оба `ok`
- `xcodebuild ... -configuration Debug ... build` — `BUILD SUCCEEDED`

## Этап 1. Тестирование

- [x] Создан Swift Test Target `AudioSubTests`
- [x] Подключены существующие тесты `MatchSpans` и `OverlayLayout`
- [x] Настроен CI для pytest
- [x] `xcodebuild` в CI

Статус: Completed

Локально `xcodebuild test` (Debug, Team ID `79KG28A6K5`) — **TEST SUCCEEDED**: `testMatchSpansAndHistoryFormat` и `testOverlayLayout`. Отдельный `xcodebuild ... build` — **BUILD SUCCEEDED**. Pytest — 150 passed.

CI на коммите `23e422a`:

- pytest, runner `macos-15`: success — https://github.com/VasyaRns/AudioSub/actions/runs/49790954472
- xcode, runner `xcode-27`: success — https://github.com/VasyaRns/AudioSub/actions/runs/49790954334

pytest на Linux не собирается: `service/src/service/debug.py` при импорте открывает `/usr/lib/libSystem.B.dylib`. Сборка Swift идёт на образе с SDK macOS 27: в `AudioSubApp.swift` есть `NSStatusItemExpandedInterfaceDelegate`, этого типа нет в SDK образа `macos-15`.

## Этап 2. Жизненный цикл записи

- [x] Таблица переходов `recordingTransition` для фаз `idle`, `failed`, `installing`, `startingLive`, `live`, `restarting`, `stopping` и флагов `startCancelled`, `liveFailure`, `restartAfterStop`
- [x] `CaptureModel` меняет фазу только через эту функцию, `@Published phase` остаётся источником для SwiftUI
- [x] `RecordingCoordinator` делает `start` / `stop` / `quit` / `stopLive`. Захват передаётся снаружи, тип тот же `ScreenCaptureAudioSource`
- [x] «Стоп» в `startingLive` только ставит отмену и не гасит процесс `serve`
- [x] `quit` по-прежнему останавливает сессию и затем гасит процесс
- [x] Ошибка старта кладётся в `.failed`. `try?` на сне перезапуска заменён явным `do/catch`; `try?` последней сессии и опроса дашборда не трогались

Статус: код и автопроверки готовы. Живой захват в этом проходе не включался.

Проверки (16 декабря 2026):

- `xcodebuild test` (Debug, Team ID `79KG28A6K5`) — **TEST SUCCEEDED**, включая `RecordingTransitionTests`
- `xcodebuild ... build` — **BUILD SUCCEEDED**
- `cd service && uv run pytest -q` — 150 passed, 1 warning

`service/API.md` не менялся. Процесс `SubtitleServer` по-прежнему создаёт `CaptureModel`: вынос в отдельный тип — этап 3.

## Этап 3. Инфраструктура

- [x] `ServiceProcessManager` запускает `serve`, сверяет `build` и останавливает процесс. Класс `SubtitleServer` не переименован
- [x] `SubtitleSocket` и `AudioRelay` остаются клиентом транскрипции
- [x] `Installer` вызывается из `CaptureModel.install`. Из `AudioRelay.push` его нет
- [x] `AppCompositionRoot` создаёт настройки, процесс, захват и координатор
- [x] `AppSettings.shared` убран. Один экземпляр корень передаёт в панель и в настройки
- [x] Протокол захвата не добавлялся: тест координатора проверяет таблицу переходов и не поднимает ScreenCaptureKit
- [x] Список приложений для настроек читает `ScreenCaptureAudioSource`. View не импортирует ScreenCaptureKit
- [x] Файлы инфраструктуры разложены по папкам отдельным коммитом, без смены логики

Статус: код и автопроверки готовы. Живой захват и дашборд после стопа в этом проходе не включались.

Проверки (16 декабря 2026):

- `xcodebuild test` (Debug, Team ID `79KG28A6K5`) — **TEST SUCCEEDED**
- `cd service && uv run pytest -q` — 149 passed, 1 skipped, 1 warning. Пропуск: `tests/test_debug.py` — psutil не отдал потоки процесса

`service/API.md` не менялся. `URL(string:)!` у сокета оставлен этапу 4.



## Этап 4. Конкурентность

- [x] `SWIFT_STRICT_CONCURRENCY = complete` на Debug проекта (`693ee8d`)
- [x] Список предупреждений снят с Debug-сборки сразу после флага и затем разобран
- [x] `@unchecked Sendable` разобраны по одному типу. Очередь `app.audiosub.sck` на месте
- [x] `stop` и `quit` отменяют задачи колбэка захвата и обрыва сервиса. Выход отменяет наблюдение за `build`
- [x] `URL(string:)!` у сокета заменён на `ServiceFailure`
- [x] Пороги зафиксированы тестом: 960 байт, очередь 100, ping 5 с, таймаут 10 с, серверная очередь 8
- [x] Языковой режим Swift 6: `SWIFT_VERSION = 6` у приложения и тестов, Debug и Release

Статус: Completed

Компилятор Xcode 27.3 — Swift 6.4.4. Режим языка у него один для шестёрки: `-swift-version 6`, не `6.4`. Предупреждений Swift в Debug-сборке не осталось.

Разобрано:

- `PipeBuffer` и `TimeoutFlag` заменены на `OSAllocatedUnfairLock`. `@unchecked` снят. Чтение пайпа по-прежнему на `DispatchQueue.global`, группа ожидания та же.
- `ScreenCaptureAudioSource` стал `@unchecked Sendable`: кадр остаётся на очереди ScreenCaptureKit, обработчики под `NSLock`. Колбэки `@Sendable`. Actor на путь кадра не ставился.
- `SubtitleSocket`, `AudioRelay`, `OnceAnswer`, `SubtitleServer`, `FileDownload` остаются `@unchecked`: замок есть, компилятор его не видит. Весь сокет в actor не оборачивался.
- Завершение процесса больше не захватывает изменяемый `self` во вложенном замыкании.
- Неверный порт сокета даёт `ServiceFailure`, а не падение. `URL(string:)!` у HTTP в `ServiceProcessManager` оставлен: этап просил только сокет.
- Координатор помнит задачи колбэков и отменяет их в `stop` и `quit`. Поколение захвата отдельно от `connection`: перезапуск сервиса не глушит ошибку того же потока. Наблюдение `build` гасится только в `quit`. На `stop` оно живёт, потому что в простое дашборд всё ещё сверяет сборку.
- «Стоп» в `startingLive` по-прежнему только флаг и не гасит `serve`. `finish()` сокета на стопе из `.live` не отменяется раньше хвоста `end`.
- Незавершённый запуск `serve` отменяется в `process.stop()`, то есть на выходе, не на «Стоп» записи.

Что убрало оставшиеся предупреждения:

- `SubtitlesFolder.url`, шрифты истории и `AppCPU.mark` читаются и пишутся на главном акторе. Папку записывает `applyLocal`.
- Текст истории и координатор прокрутки на главном акторе. `NSScrollView.didLiveScrollNotification` приходит на очередь `.main` и зовёт координатор. Токен наблюдателя снимается в `deinit`.
- Методы делегата меню-бара на главном акторе. Conformance к `NSStatusItemExpandedInterfaceDelegate` помечен `@preconcurrency`: протокол AppKit изоляцию не объявляет.
- Прогресс загрузки модели передаётся замыканием `@MainActor`.
- Лишний `internal(set)` снят. `hotKeyID` — `let`: `RegisterEventHotKey` этот идентификатор не меняет.

Проверки (16 декабря 2026), уже с `-swift-version 6`:

- `xcodebuild test` (Debug, Team ID `79KG28A6K5`, strict concurrency) — **TEST SUCCEEDED**, включая `StreamThresholdTests`. Предупреждений Swift нет
- `cd service && uv run pytest -q` — 150 passed, 1 skipped, 1 warning

`service/API.md` не менялся. Живой стоп во время речи в этом проходе не включался: хвост `end` в коде по-прежнему уходит из `finish()` до `close()`.

## Этап 5. Design System и UI

- [x] Цвета экранов в `DesignSystem/Tokens.swift` (`ColorToken`). Hex `#0A84FF`, `#30D158`, `#FF453A`, `#2A2A2F`, `#35353B`, `#3C3C43` и остальные компоненты бывшей `Palette` заданы один раз
- [x] `PressableButtonStyle` в `DesignSystem/Styles.swift`. Стиль тот же: нажатие 0.75, выключенная кнопка 0.5
- [x] Дашборд, настройки, история, модели и панель меню-бара берут `ColorToken`. Подсветка текста истории берёт `ColorToken.AppKit`
- [x] `Palette` и `Ink` удалены. Ссылок на `Palette` в Swift нет
- [x] Оверлей не переписывался: `NSPanel`, `.statusBar`, `canJoinAllSpaces`, `fullScreenAuxiliary`, `lineLimit` в `SubtitlePanel.swift` без диффа
- [x] Карточку, пустое состояние и `FieldButtonStyle` не выносил: радиусы карточек разные, пустые тексты разные, стиль поля только в настройках
- [ ] Живое сравнение дашборда и панели с `docs/design/`
- [ ] Клавиатура сайдбара, VoiceOver и второй монитор

Статус: Completed

Экраны по папкам `Features/` не переносились: дорожная карта запрещает мешать перенос файлов и цвета в одном изменении. Отступы, шрифты и `lineLimit` не менялись.

Контраст посчитан по тем же sRGB, без смены цветов. Подпись `#919191` на карточке `#2A2A2F` ≈ 4.53:1 (прежний `#71717A` был ≈ 2.95:1). Обычный серый `#A1A1AA` на карточке ≈ 5.57:1, то есть tertiary по-прежнему темнее secondary. Белый на акценте `#0A84FF` ≈ 3.65:1 и оставлен: так задано в `AGENTS.md` и в `docs/QA.md` (`contrast-tertiary`).

Сайдбар по-прежнему двигает выбор через `onMoveCommand` и не зацикливает края. Список истории зажимает индекс. Это не прогонялось с включённой навигацией с клавиатуры.

Проверки (16 декабря 2026):

- `xcodebuild test` (Debug, Team ID `79KG28A6K5`) — **TEST SUCCEEDED**, 29 тестов, включая `OverlayLayoutTests`. Предупреждений Swift нет
- Отдельный `xcodebuild build` не запускался: test уже собрал Debug

`service/API.md` не менялся. Pytest не запускался: этап его не меняет.

Сверка макетов (16 декабря 2026): Figma, страница Redesign, кадры те же, что PNG в `docs/design/`. Скриншоты из Figma успели только для панели 320×379 и 320×360, дальше лимит MCP. PNG дашборда, истории, моделей и настроек прочитаны. Живое окно не открылось: приложение `LSUIElement`, окна нет, пока не нажата иконка в меню-баре, а у osascript нет доступа к упрощённому доступу. Окно по умолчанию остаётся 1120×720, минимум 960×560, список истории 276 pt, панель 320 pt.

Следом, без смены этих размеров: колонка настроек и моделей (уже не шире 860) стоит по центру широкого окна, дашборд не растягивается дальше 1120 и тоже по центру, читалка истории не шире 840. Подпись героя может занять две строки, длинное значение в «Проверках» обрезается посередине.

## Этап 6. Python

- [x] Тест поверхности импорта: имена `server`, `api`, `main` и тестов, плюс приватные имена из `PROJECT_STRUCTURE.md`
- [x] Разбор файла в `service/library/text.py`. `service.index` реэкспортирует те же объекты
- [x] Процентиль, CPU и свободное место в `service/library/health.py`. Формулы не смешаны с `freshness`, `hub` и `debug`
- [x] Журнал в `service/library/journal.py`. Патч `service.index._disk_free` до журнала не доходит: таких патчей в тестах нет
- [x] Правила фразы в `service/filters.py`. На `server` те же имена. Кадр `id` / `start` / `end` / `text` / `partial` и текст `end` не менялись
- [x] `hub.py` и `registry.py` не раскладывались

Статус: Completed

Проверки (17 декабря 2026):

- `cd service && uv run pytest -q` — 156 passed, 1 skipped, 1 warning. Пропуск прежний: `tests/test_debug.py`, psutil не отдал потоки процесса
- Смоук `UV_PROJECT_ENVIRONMENT` во временный каталог, `uv sync --no-editable --no-dev --frozen`: `service.index`, `service.library` и `service.filters` импортируются из `site-packages`. Проектный `.venv` остался на `src/service/index.py`
- `xcodebuild ... -configuration Debug ... build` — **BUILD SUCCEEDED**. В бандле есть `library/text.py`, `health.py`, `journal.py` и `filters.py`

`service/API.md` не менялся. Живой сокет и HTTP из приложения в этом проходе не включались.

## Этап 7. Подпись и песочница

- [x] Текущие флаги сверены с `pbxproj` и с подписью Debug-сборки. Записаны в `docs/architecture/SIGNING.md`
- [x] Список того, что песочница заденет: запись экрана и системный звук, Документы и Application Support, дочерние `uv` и Python, сеть установщика
- [x] `ENABLE_APP_SANDBOX` не включался. `Signing.xcconfig` не менялся. Сертификат в репозиторий не клался
- [x] Шаги Developer ID и notarization описаны и в этом проходе не выполнялись
- [x] Ответ владельца (17 декабря 2026): приложение нужно ставить на другие Mac. Повседневный `Signing.xcconfig` остаётся Apple Development
- [ ] Notarization. Не запускалась. В связке ключей только Apple Development, сертификата Developer ID Application нет. `get-task-allow` в текущей подписи есть. Скачанные uv и Python в бандл не входят

Статус: документ готов, раздача решена. Выпуск наружу не закрыт.

Проверки (17 декабря 2026):

- `xcodebuild ... -configuration Debug ... build` — **BUILD SUCCEEDED**. Личность та же: Apple Development, Team ID `79KG28A6K5`, hardened runtime (`flags=0x10000(runtime)`). Файла entitlements в проекте нет. В подписи есть только внедрённый Xcode `com.apple.security.get-task-allow`
- Release не пересобирался. Сборка `build-release` от 16 декабря подписана так же
- Notarization не запускалась. `security find-identity -p codesigning`: одна личность, Apple Development

`service/API.md` не менялся. Pytest не запускался: этап его не меняет.

## Этап 8. Итоговый аудит

- [x] Сверены слои: `RecordingPhase`, `HistoryFormat`, `MatchSpans`, `TranscriptFile` не импортируют SwiftUI, AppKit, ScreenCaptureKit и `URLSession`. `SubtitleLines` остаётся в файле окна
- [x] Infrastructure не показывает окна и не читает `@Published` экрана
- [x] Прогнаны pytest, `xcodebuild test` и `xcodebuild build`. Вывод в `docs/architecture/FINAL_REPORT.md`
- [x] Остаток долга короче снимка 16 декабря. Следом экраны, координатор и фаза переехали в `Features`, история и каталог моделей разрезаны, pytest без пропуска и warning
- [ ] Живой захват, клавиатура сайдбара, VoiceOver, второй монитор, Release и notarization. В этом проходе не запускались

Статус: Completed

Аудит код не менял. Добор остатков менял Swift и dev-зависимость тестов. `service/API.md` не менялся.

Проверки (17 декабря 2026):

- `cd service && uv run pytest -q` — 156 passed, 1 skipped, 1 warning, 2.18 с. Пропуск прежний: `tests/test_debug.py`, psutil не отдал потоки
- `xcodebuild test` (Debug, Team ID `79KG28A6K5`) — **TEST SUCCEEDED**, 29 тестов. Предупреждений Swift нет
- `xcodebuild ... -configuration Debug ... build` — **BUILD SUCCEEDED**

`SWIFT_STRICT_CONCURRENCY = complete` проверен сборкой Debug. На Release этого ключа нет, Release не собирался. Песочница по-прежнему выключена. Notarization не запускалась.

Следом в том же дне закрыты остатки отчёта: экраны, координатор и фаза в `Features`, `HistoryStore` и `TranscriptEdits` отдельно, каталог моделей и оверлей вынесены из `CaptureModel`, HTTP-клиент собирает `ServiceEndpoint.client()`, сокет, реле и сервер стали проверяемым `Sendable`.

Проверки этого добора:

- `cd service && uv run pytest -q` вне песочницы — 157 passed, 2.51 с. Пропуска и warning нет. `httpx` заменён на `httpx2==2.18.1`, его просит Starlette 1.10
- `xcodebuild test` (Debug, Team ID `79KG28A6K5`) — **TEST SUCCEEDED**, 29 тестов

Живой захват после переноса не включался.
