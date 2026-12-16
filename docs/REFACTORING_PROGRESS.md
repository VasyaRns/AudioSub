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

- [x] `SWIFT_STRICT_CONCURRENCY = complete` на Debug проекта (`693ee8d`). Release и `SWIFT_VERSION = 5.0` не менялись
- [x] Список предупреждений снят с Debug-сборки сразу после флага
- [x] `@unchecked Sendable` разобраны по одному типу. Очередь `app.audiosub.sck` на месте
- [x] `stop` и `quit` отменяют задачи колбэка захвата и обрыва сервиса. Выход отменяет наблюдение за `build`
- [x] `URL(string:)!` у сокета заменён на `ServiceFailure`
- [x] Пороги зафиксированы тестом: 960 байт, очередь 100, ping 5 с, таймаут 10 с, серверная очередь 8
- [ ] Языковой режим Swift 6

Статус: In Progress

Swift 6 не включён: после правок предупреждения не нулевые. Ниже то, что им мешает.

Разобрано:

- `PipeBuffer` и `TimeoutFlag` заменены на `OSAllocatedUnfairLock`. `@unchecked` снят. Чтение пайпа по-прежнему на `DispatchQueue.global`, группа ожидания та же.
- `ScreenCaptureAudioSource` стал `@unchecked Sendable`: кадр остаётся на очереди ScreenCaptureKit, обработчики под `NSLock`. Колбэки `@Sendable`. Actor на путь кадра не ставился.
- `SubtitleSocket`, `AudioRelay`, `OnceAnswer`, `SubtitleServer`, `FileDownload` остаются `@unchecked`: замок есть, компилятор его не видит. Весь сокет в actor не оборачивался.
- Завершение процесса больше не захватывает изменяемый `self` во вложенном замыкании.
- Неверный порт сокета даёт `ServiceFailure`, а не падение. `URL(string:)!` у HTTP в `ServiceProcessManager` оставлен: этап просил только сокет.
- Координатор помнит задачи колбэков и отменяет их в `stop` и `quit`. Поколение захвата отдельно от `connection`: перезапуск сервиса не глушит ошибку того же потока. Наблюдение `build` гасится только в `quit`. На `stop` оно живёт, потому что в простое дашборд всё ещё сверяет сборку.
- «Стоп» в `startingLive` по-прежнему только флаг и не гасит `serve`. `finish()` сокета на стопе из `.live` не отменяется раньше хвоста `end`.
- Незавершённый запуск `serve` отменяется в `process.stop()`, то есть на выходе, не на «Стоп» записи.

Предупреждения Debug после этих правок. Это ошибки в режиме Swift 6:

- `AudioSubApp.swift:576` — `StatusBarQuitMenu` и `NSStatusItemExpandedInterfaceDelegate`
- `TranscriptFile.swift:5` — изменяемый `SubtitlesFolder.url`
- `HistoryView.swift:1061` и `:1062` — `bodyFont`, `timeFont` (`NSFont`)
- `HistoryView.swift:1125`, `:1127`, `:1186`, `:1269`–`:1272` — `selectedRange`, `string`, захват `coordinator`, `documentView` / `bounds` / `frame`. Файлы истории в этом этапе не менялись; строки с полной сборки сразу после флага
- `DashboardView.swift:634` — `AppCPU.mark`
- `ServiceAPI.swift:199` и `ModelsView.swift:355` — замыкание прогресса загрузки `(Int, Int) -> Void`

Ещё предупреждения, не про режим Swift 6: лишний `internal(set)` в `AudioSubApp.swift` (строки 27, 45, 47, 55, 57, 58) и `hotKeyID` в `AppSettings.swift`, который просится в `let`.

Проверки (16 декабря 2026):

- `xcodebuild test` (Debug, Team ID `79KG28A6K5`, strict concurrency) — **TEST SUCCEEDED**, включая `StreamThresholdTests`
- `cd service && uv run pytest -q` — 150 passed, 1 skipped, 1 warning

`service/API.md` не менялся. Живой стоп во время речи в этом проходе не включался: хвост `end` в коде по-прежнему уходит из `finish()` до `close()`.

## Этап 5. Design System и UI

Статус: Not Started

## Этап 6. Python

Статус: Not Started

## Этап 7. Подпись и песочница

Статус: Not Started

Открытый вопрос: приложение остаётся на этой машине или его нужно ставить на другие Mac?

## Этап 8. Итоговый аудит

Статус: Not Started
