# Подпись и песочница

Этап 7. Флаги сборки не менялись. `ENABLE_APP_SANDBOX` остаётся `NO`. `app/Signing.xcconfig` не менялся. Сертификат в репозиторий не кладётся. Notarization не запускалась.

17 декабря 2026 владелец решил: приложение нужно ставить на другие Mac. Повседневная подпись из `Signing.xcconfig` от этого не меняется: Debug и Release делят одну личность Apple Development, а подпись Developer ID на каждый локальный запуск ломает отладчик. Выпуск наружу — отдельная сборка, её в этом проходе не делали.

## Как подписано сейчас

Источник: таргет AudioSub в `app/AudioSub.xcodeproj/project.pbxproj`, конфигурации Debug и Release, плюс `app/Signing.xcconfig`.

- Песочница приложения: `ENABLE_APP_SANDBOX = NO`.
- Hardened runtime: `ENABLE_HARDENED_RUNTIME = YES`.
- Файла entitlements нет. Ключа `CODE_SIGN_ENTITLEMENTS` нет. В репозитории нет `*.entitlements`.
- Подпись: `CODE_SIGN_STYLE = Manual`, `CODE_SIGN_IDENTITY = Apple Development`. Team ID лежит в `Signing.xcconfig` (`79KG28A6K5`).
- Профиля в бандле нет.

Песочница скриптов сборки — другой флаг. У таргета `ENABLE_USER_SCRIPT_SANDBOXING = NO`, на уровне проекта `YES`. Фаза Bundle service пишет файлы сервиса в бандл при выключенной песочнице скриптов. На запущенное приложение этот флаг не действует.

Проверка 17 декабря 2026: `xcodebuild -project app/AudioSub.xcodeproj -scheme AudioSub -configuration Debug -derivedDataPath build DEVELOPMENT_TEAM=79KG28A6K5 CODE_SIGN_IDENTITY="Apple Development" build` — `BUILD SUCCEEDED`. `codesign -d` у `build/Build/Products/Debug/AudioSub.app`:

- личность Apple Development, `TeamIdentifier=79KG28A6K5`;
- `flags=0x10000(runtime)` — hardened runtime включён;
- единственный entitlement в подписи: `com.apple.security.get-task-allow` = true.

Этого ключа в репозитории нет. Его подставляет Xcode к подписи Apple Development. Для нотаризации Apple требует, чтобы `get-task-allow` не было.

Release в этом проходе не пересобирался. Уже лежавшая сборка `build-release` от 16 декабря 2026 подписана той же личностью, с тем же `runtime` и тем же `get-task-allow`. В `pbxproj` у Release те же `ENABLE_APP_SANDBOX` и `ENABLE_HARDENED_RUNTIME`, что у Debug.

## Почему песочницу не включаем

Отдельного плана исключений нет, захват в песочнице не проверялся. Флаг не переключался: один `ENABLE_APP_SANDBOX = YES` ломает захват, установщик и папку субтитров. Как именно отказ проявится, не измерялось.

Что приложение уже делает и что придётся разрешать отдельно, если песочницу когда-нибудь включат:

1. Запись экрана и системный звук. Живой захват идёт через ScreenCaptureKit (`ScreenCaptureAudioSource`). Доступ спрашивается `CGPreflightScreenCaptureAccess` и `CGRequestScreenCaptureAccess`. В `Info.plist` есть `NSScreenCaptureUsageDescription` и `NSAudioCaptureUsageDescription`. Это разрешение TCC, не файл entitlements.
2. Файлы вне бандла. Расшифровки пишет `~/Documents/Subtitles` — это источник правды. Настройки — `~/Library/Application Support/Subtitles/settings.json`. Установка — `~/Library/Application Support/AudioSub`: `bin/uv`, Python, `venv`, модель. В Debug сервис пишет `/tmp/audiosub-live.wav`. Эти пути собраны от `homeDirectoryForCurrentUser`, то есть от домашней папки пользователя. Песочница такой доступ снаружи контейнера не даёт, пока нет отдельного исключения. Отказ в этом проходе не воспроизводили: флаг не включали.
3. Дочерний процесс. Установщик запускает `bin/uv` и `/usr/bin/tar`. Сервис запускает `python -m service.main` из venv (`ServiceRunner`). `uv sync` затем качает Python и колёса и запускает их. Эти файлы лежат вне подписанного бандла и подписаны не командой приложения.
4. Сеть установщика. Приложение качает uv с `github.com/astral-sh/uv`, Silero VAD и GigaAM с `huggingface.co`. Дальше сеть нужна самому uv (`UV_PYTHON_DOWNLOADS=automatic`). Живые субтитры по этим адресам не ходят: HTTP и WebSocket только на `127.0.0.1`, сервису при старте ставится `HF_HUB_OFFLINE=1`.

Запуск при входе идёт через `SMAppService.mainApp`. Отдельного entitlement для него в проекте нет.

## Что блокирует чужой Mac

Решение ставить на другие Mac есть. Выпуска ещё нет. 17 декабря 2026 в связке ключей одна годная личность: Apple Development. Сертификата Developer ID Application нет. Служба нотаризации для прямой раздачи принимает именно его. Apple Development, Mac Distribution и ad hoc для этого выпуска она не берёт ([Notarizing macOS software before distribution](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)).

Даже после появления Developer ID текущая подпись с `get-task-allow` на нотаризацию не годится. Этот ключ должен отсутствовать в той сборке, которую отдают.

uv, Python и колёса скачиваются после установки, в Application Support, не внутрь `.app`. Нотаризация бандла их не покрывает. На другой машине Gatekeeper может остановить эти скачанные программы, даже если само приложение нотаризовано. Этот блокер в этапе не закрывался.

## Шаги выпуска, которые не выполнялись

Владелец уже решил раздавать приложение. Шаги ниже ждут сертификат Developer ID Application в связке ключей. В репозиторий сертификат, пароль приложения и ключ App Store Connect не класть. `Signing.xcconfig` оставить на Apple Development: им собирается обычный Debug. Личность Developer ID подставлять только в команду выпуска, когда сертификат появится и это отдельно попросят.

1. Сертификат Developer ID Application у Account Holder, в связке ключей.
2. Release-сборка этой личностью. Hardened runtime уже включён. В рабочей раздаче Xcode ставит метку времени. В подписи не должно быть `get-task-allow`.
3. Нотаризация. С 1 ноября 2023 служба не принимает `altool`. В Organizer: Archive, Distribute App, Developer ID, Upload. Из командной строки: `xcrun notarytool store-credentials`, затем `xcrun notarytool submit` на zip или архив с `--keychain-profile` и `--wait` ([Customizing the notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)).
4. После статуса Accepted: `xcrun stapler staple` на файл, который отдаёте пользователю.
5. На другом Mac проверить захват системного звука, запись в `~/Documents/Subtitles` и кнопку «Установить». Этот проход так не проверялся.

Notarization в этом этапе не запускалась.
