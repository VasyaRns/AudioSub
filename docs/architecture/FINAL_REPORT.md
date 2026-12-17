# Итоговый отчёт рефакторинга

Дата: 17 декабря 2026. Ветка `refactor/architecture`. Код приложения в этом проходе не менялся: ни Swift, ни Python, ни `service/API.md`. Новый разрез не начинался.

Этапы 0–7 владелец не отменял. Исходный список — `PROJECT_AUDIT.md` (снимок 16 декабря). Цель слоёв — `TARGET_ARCHITECTURE.md`.

## Проверки этого прохода

- `cd service && uv run pytest -q` — 156 passed, 1 skipped, 1 warning, 2.18 с. Пропуск: `tests/test_debug.py:67`, psutil не отдал потоки процесса. Warning: `StarletteDeprecationWarning` в `fastapi/testclient.py` (`httpx` / `starlette.testclient`).
- `xcodebuild -project app/AudioSub.xcodeproj -scheme AudioSub -configuration Debug -destination 'platform=macOS' -derivedDataPath build DEVELOPMENT_TEAM=79KG28A6K5 CODE_SIGN_IDENTITY="Apple Development" test` — **TEST SUCCEEDED**, 29 тестов, 0 падений. Предупреждений Swift нет. В логе есть сбой плагина CoreDevice и «CoreSimulator is out of date»; на результат теста это не повлияло. Единственный `warning:` — `appintentsmetadataprocessor`, метаданные App Intents пропущены.
- Та же команда с `build` вместо `test`, без `-destination` — **BUILD SUCCEEDED**. Это повторная Debug-сборка в том же `build/` сразу после тестов.

В `project.pbxproj` этого прохода: `SWIFT_VERSION = 6` у Debug и Release, у приложения и у тестов. `SWIFT_STRICT_CONCURRENCY = complete` стоит только у проектного Debug. `ENABLE_APP_SANDBOX = NO` в Debug и Release.

Не прогонялось, поэтому не считается сделанным:

- Release-сборка и предупреждения Swift в Release.
- `codesign -d`. Подпись не перепроверялась; прошлый разбор — `SIGNING.md` (17 декабря).
- GitHub Actions. Workflow `pytest.yml` и `xcode.yml` в репозитории есть. Зелёный прогон CI в этом проходе не смотрелся.
- Живой захват, стоп во время речи, дашборд после стопа.
- Клавиатура сайдбара, VoiceOver, второй монитор. В этапе 5 эти пункты остались пустыми, хотя статус этапа записан Completed.
- Notarization. Сертификата Developer ID по-прежнему нет, шаг не запускался.

## Слои

Зависимости, которые карта требует от Domain, у отдельных файлов соблюдены.

| Файл | Импорты |
| --- | --- |
| `RecordingPhase.swift` | нет |
| `HistoryFormat.swift` | Foundation |
| `MatchSpans.swift` | Foundation |
| `TranscriptFile.swift` | Foundation |

SwiftUI, AppKit, ScreenCaptureKit и `URLSession` в этих файлах нет.

`SubtitleLines` живёт в `SubtitlePanel.swift`. Файл импортирует SwiftUI и AppKit, метрики шрифта идут через `NSFont`. Отдельного файла Domain для вёрстки хвоста нет: этап 5 оверлей не переписывал.

`RecordingCoordinator` не вызывает `SCStream` и не собирает HTTP. Импорт AppKit в нём один: `NSApp.terminate` на выходе. Захват он держит как `ScreenCaptureAudioSource` и зовёт `startStreaming`.

Infrastructure не показывает окна и не читает `@Published` экрана. SwiftUI в этих файлах нет. ScreenCaptureKit импортирует только `ScreenCaptureAudioSource`. `URLSession` остаётся в сокете, `ServiceAPI` и установщике. `ServiceProcessManager` фазу `.live` не ставит. `Installer` вызывается из `CaptureModel.install`, не из цикла кадра.

Папки, которые уже совпадают с картой: `App/AppCompositionRoot.swift`, `Features/Settings/AppSettings.swift`, `Infrastructure/AudioCapture`, `Transcription`, `Networking`, `Process`, `Installation`, `DesignSystem`.

Плоскими остались экран, координатор, фаза, история, модели, настройки, `HistoryFormat`, `MatchSpans`, `TranscriptFile`, `SubtitlePanel`. Этап 5 прямо не переносил экраны в `Features/`: цвета и перенос файлов в одном изменении карта запрещает. Отдельного переноса после этого не было.

Python зеркалом слоёв Swift не стал. Журнал, разбор текста и здоровье лежат в `service/library/`, `index.py` их реэкспортирует. Правила фразы — в `filters.py`, `server.py` импортирует те же имена. `hub.py` и `registry.py` не раскладывались. `percentile` / `_percentile`, `_disk_free` / `disk_free` и три разных CPU по-прежнему разные функции.

`AppSettings.shared` нет. Один экземпляр собирает `AppCompositionRoot`. Синглтоны `GlobalHotKey.shared` и `StatusBarQuitMenu.shared` на месте.

## Долг

Короче исходного аудита. Закрыто тем способом, который был записан в карте:

- ARCH-04, ARCH-05. `index.py` — реэкспорт. `library/journal.py` 730 строк. `server.py` 630 строк, было 793.
- TEST-01, TEST-02, TEST-03. Таргет `AudioSubTests`, 4 файла, 532 строки. Переходы фазы и пороги (960 байт, очередь 100, ping 5 с, таймаут 10 с, серверная очередь 8) покрыты тестом.
- CONC-01. Языковой режим Swift 6 включён. Строгая проверка гонок в этом проходе гонялась на Debug и предупреждений Swift не дала. На Release ключ `SWIFT_STRICT_CONCURRENCY` не стоит, Release здесь не собирался.
- CONC-03. Координатор держит задачи колбэков захвата и обрыва сервиса и гасит их в `stop` и `quit`. Наблюдение за `build` гасит только `quit`.
- STATE-01. Флаги `startCancelled`, `liveFailure`, `restartAfterStop` входят в `RecordingSnapshot`. Фазу меняет `recordingTransition`.
- DESIGN-01 в части цветов. `Palette` нет, экраны берут `ColorToken`. `FieldButtonStyle` не выносился: он один и только в настройках.
- SEC-03 для сокета. `URL(string: "ws://...")!` заменён на `ServiceFailure`.

Осталось.

- ARCH-01, уже уже. Установка и каталог моделей в `ModelLibrary`, оверлей в `LiveOverlay`, хоткей вешает `AppCompositionRoot`. `CaptureModel` по-прежнему держит `@Published phase` для SwiftUI, уровень, последнюю сессию и тонкие вызовы библиотеки.
- ARCH-02. `HistoryStore` и `TranscriptEdits` вынесены. Вьюхи истории остались в `HistoryView.swift`, приватные виды вместе с ними.
- ARCH-03. `ServiceAPI` собирает только `ServiceEndpoint.client()`.
- CONC-02. `SubtitleSocket`, `AudioRelay`, `OnceAnswer` и `SubtitleServer` — проверяемый `Sendable`, состояние в `OSAllocatedUnfairLock`. `@unchecked` остался у приватного делегата захвата (`NSObject` не `Sendable`) и у `FileDownload`.
- CONC-04. `try?` на последней сессии панели и на опросе `/health` и `/stats` дашборда. Для отсутствующего файла настроек это по-прежнему дефолт.
- PERF-01. Общей задержки «конец речи → текст на экране» нет. Пороги кадров тестом зафиксированы, новая система метрик не строилась.
- SEC-01. Песочница выключена. Флаг в этом рефакторинге не включался: он ломает захват, `uv` и папку субтитров. Это не «песочница готова».
- SEC-02, заблокировано. Раздача на другие Mac нужна, сертификата Developer ID Application нет, notarization не запускалась. Повседневная подпись — Apple Development.
- Хвост `URL(string:)!`, не сокет: постоянные https в `Installer`, `http://127.0.0.1` в `ServiceProcessManager`, URL настроек системы в `AudioSource`. Этап 4 просил убрать только адрес сокета.

Размеры сейчас: Swift-приложение 24 файла, 8511 строк (было 17 и 7670). Python `src/service` 25 файлов, 5187 строк. Тесты сервиса 10 файлов, 2946 строк, 156 passed.

В `main` эта ветка не сливается, пока владелец отдельно не попросит.

## Выход во время хвоста

Дополнительный проход после отчёта выше. Распознавание, формат PCM и текст `end` не менялись.

«Остановить запись» в `.live` уже переводит фазу в `.stopping` и ждёт `socket.finish()`: сервис дораспознаёт хвост и пишет фразу в файл. «Выход» в этой фазе раньше получал эффект `.none` и сразу вызывал `process.stop()`. Процесс умирал внутри `recognize`, последняя фраза не попадала ни в сокет, ни в журнал.

Теперь `requestQuit` из `.stopping` даёт `joinStop`. Координатор дожидается уже запущенной задачи хвоста и только потом гасит `serve`. Второй `stopLive` не создаётся. Повторный «Стоп» по-прежнему ничего не делает. Quit во время Start, Stop во время Start и Quit во время Restart в этом проходе не переписывались: у старта хвоста ещё нет, у перезапуска сокет уже закрыт.

Документы снова в репозитории. Строка `docs/` убрана из `.gitignore`. Игнорируется только `docs/local/`. `docs/architecture/SIGNING.md` добавлен: раньше он был только на диске.

Проверки 17 декабря 2026:

- `cd service && uv run pytest -q` — 157 passed, 1 skipped, 2.81 с. Новый тест: `test_delayed_final_reaches_socket_and_journal_if_client_waits`.
- `xcodebuild -project app/AudioSub.xcodeproj -scheme AudioSub -configuration Debug -destination 'platform=macOS' -derivedDataPath build DEVELOPMENT_TEAM=79KG28A6K5 CODE_SIGN_IDENTITY="Apple Development" test` — **TEST SUCCEEDED**, 30 тестов, 0 падений. Новый тест: `testQuitWhileStoppingWaitsForTail`. Предупреждений Swift нет. В логе по-прежнему сбой плагина CoreDevice, «CoreSimulator is out of date» и `warning` у `appintentsmetadataprocessor`.
- Та же команда с `build` вместо `test`, без `-destination` — **BUILD SUCCEEDED**.

Живой сценарий «Стоп, сразу Выход, последняя фраза в файле» в этом проходе не запускался. Шаги лежат в `docs/QA.md`, раздел `quit-during-tail`.
