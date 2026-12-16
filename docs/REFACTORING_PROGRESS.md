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

Статус: Not Started

## Этап 5. Design System и UI

Статус: Not Started

## Этап 6. Python

Статус: Not Started

## Этап 7. Подпись и песочница

Статус: Not Started

Открытый вопрос: приложение остаётся на этой машине или его нужно ставить на другие Mac?

## Этап 8. Итоговый аудит

Статус: Not Started
