# AudioSub Refactoring Progress

Код приложения на этапе 0 не менялся. Отмечено только то, что уже сделано и проверено.

Рефакторинг ведётся в ветке `refactor/architecture`, не в `main`. Ветка ещё не создана: её открываем от `main` перед первым коммитом. Эти документы коммитятся туда, не в `main`. Обратно в `main` не сливается, пока владелец отдельно не попросит.

## Этап 0. Анализ

- [x] Изучена структура Swift, Python, `pbxproj`, протокол, захват, процесс, установка, фаза записи, оверлей
- [x] Составлена карта зависимостей
- [x] Зафиксирован технический долг в `docs/architecture/PROJECT_AUDIT.md`
- [x] Подготовлена целевая архитектура `docs/architecture/TARGET_ARCHITECTURE.md`
- [x] Подготовлены структура и дорожная карта
- [ ] План подтверждён владельцем

Статус: In Progress

Проверки этого прохода (16 декабря 2026):

- `cd service && uv run pytest -q` — 150 passed, 1 warning, 2.79 с
- Swift `MatchSpans` и `OverlayLayout` через `swiftc` — оба `ok`
- `xcodebuild ... -configuration Debug ... build` — `BUILD SUCCEEDED`

## Этап 1. Тестирование

- [ ] Создан Swift Test Target
- [ ] Подключены существующие тесты
- [ ] Настроен CI для pytest
- [ ] `xcodebuild` в CI

Статус: Not Started

`xcodebuild` в CI заранее считается заблокированным, пока нет macOS runner. Это не отменяет локальный `xcodebuild test` как приёмку этапа.

## Этап 2. Жизненный цикл записи

Статус: Not Started

## Этап 3. Инфраструктура

Статус: Not Started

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
