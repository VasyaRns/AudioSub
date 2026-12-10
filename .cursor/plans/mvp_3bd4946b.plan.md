---
name: "Локальные модели MVP"
overview: "Универсальный реестр локальных весов и лаконичная панель меню-бара: выбор модели, загрузка папки, запись 10 с и свёрнутые настройки. Сети в этом этапе нет."
todos:
  - id: "scaffold"
    content: "uv-проект service/ (пакет src/service), onnx-asr==0.12.0 + onnxruntime==1.27.0 + tomlkit, без hub extra и без torch"
    status: completed
  - id: "registry"
    content: "models.toml в Application Support и реестр: active, backend, path, options; api/huggingface — ошибка этапа; запись через tomlkit"
    status: completed
  - id: "onnx-backend"
    content: "Бэкенд onnx-asr: проверка папки до загрузки, providers=CPU по умолчанию, ленивый импорт, transcribe_file с таймингами"
    status: completed
  - id: "cli-tests"
    content: "CLI list/use/add/check/transcribe с --json и кодами ошибок; тесты реестра, локального пути, пустого WAV без сети"
    status: completed
  - id: "runner"
    content: "Swift ServiceRunner: .venv/bin/python, async Process без deadlock пайпов, таймаут, разбор JSON"
    status: completed
  - id: "menu-ui"
    content: "Панель меню-бара: одно состояние-enum, модель, загрузка папки, запись с отсчётом, текст с копированием, свёрнутые настройки, «Выйти»"
    status: completed
isProject: false
---

# Локальные веса: универсальный реестр

Интерпретация: в этом этапе распознавание только из файлов на диске, а управление им — одна панель меню-бара. Три модели GigaAM в код не зашиваются. Платные API, автозагрузка с Hugging Face, `check-updates`, потоковый RNN-T и Silero VAD не делаются: схема реестра их не блокирует, реализации нет.

## Что изменилось после исследования

Проверено по исходникам wheel `onnx-asr==0.12.0` и замером на этой машине (GigaAM v3 e2e CTC int8, 9,3 с русской речи, PCM16 16 кГц).

| Было в плане | Стало | Почему |
|---|---|---|
| `onnxruntime==1.23.2` | `onnxruntime==1.27.0` | 1.23.2 устарела (актуальная 1.32.0). onnx-asr 0.12.0 исключает 1.24.1, 1.25.*, 1.26.0. 1.27.0 — последний релиз до onnx-asr 0.12.0, с ней сделан замер. Новее — после смоук-теста |
| провайдер не указан | `providers=["CPUExecutionProvider"]` по умолчанию | onnx-asr берёт `rt.get_available_providers()`, на Mac первым идёт CoreML. Замер: CPU загрузка 0,37 с + распознавание 0,10 с; CoreML 2,8 с + 0,27–0,67 с. Текст одинаковый |
| панель зовёт `uv run …` | панель зовёт `service/.venv/bin/python -m service.main` | `uv` не в PATH GUI-приложения (и сейчас не установлен вовсе); `uv run` ещё и проверяет lock на каждом вызове. Из терминала команды из AGENTS.md не меняются |
| путь к `service/` из схемы `AUDIOSUB_ROOT` | из `UserDefaults`, задаётся кнопкой в настройках; env — только начальное значение | переменные схемы есть лишь при запуске из Xcode, а ручная проверка идёт через `open AudioSub.app` |
| `service/models.toml` | `~/Library/Application Support/AudioSub/models.toml`, override `AUDIOSUB_MODELS` | реестр пишет приложение и в нём личные пути; исходники не должны меняться от кликов. В репозитории `service/models.example.toml` |
| `HF_HUB_OFFLINE=1` как защита | защита — проверка папки до `load_model`; env оставляем страховкой | в `resolver.py` существующая папка сразу даёт `offline=True`; несуществующая — попытка скачать (а без hub extra — `ImportError`) |
| нет проверки входа | пустой или нулевой WAV — ошибка CLI до модели | onnx-asr на пустом WAV падает невнятным `ValueError: can't extend empty axis` |
| постоянный процесс «позже» | подтверждено: в MVP не нужен | холодный `transcribe` ≈ 0,6–1,3 с на 10 с аудио |

## Сервис: структура

Проект uv в [service/](service/), пакет в `service/src/service/` (`uv init --package`, бэкенд `uv_build`). Пакет ставится в `.venv` editable, поэтому `python -m service.main` работает из любого каталога. `requires-python >= 3.11`, `.python-version` — `3.12` (uv сам скачает 3.12 при `uv sync`; в Homebrew её нет).

Зависимости, точные версии:

- `onnx-asr==0.12.0` — без extra `hub` и без `cpu`, onnxruntime ставим явно.
- `onnxruntime==1.27.0`.
- `tomlkit==0.15.3` — новая зависимость: `tomllib` только читает, а `use`/`add` должны писать TOML, сохраняя комментарии пользователя и корректно квотируя ключи из имён папок (пробелы, кириллица). Ручная правка строк для этого хрупкая.
- dev: `pytest`.

```
service/
  pyproject.toml
  models.example.toml
  src/service/
    __init__.py
    main.py          # argparse, --json, коды выхода
    registry.py      # чтение/запись models.toml
    backends/
      __init__.py    # BACKENDS: dict[str, type[Backend]], register()
      onnx_asr.py
  tests/
```

## Реестр

Файл: `$AUDIOSUB_MODELS` или `~/Library/Application Support/AudioSub/models.toml`. Если файла нет, реестр пустой; первый `add` создаёт каталог и файл. Смена модели — строка `active`.

```toml
active = "gigaam-v3-e2e-ctc"

[models.gigaam-v3-e2e-ctc]
kind = "offline"
language = "ru"
backend = "onnx-asr"
path = "~/models/gigaam-v3-e2e-ctc"

[models.gigaam-v3-e2e-ctc.options]
model = "gigaam-v3-e2e-ctc"
quantization = "int8"
# providers = ["CPUExecutionProvider"]  # по умолчанию; CoreML на int8 медленнее
```

Поля записи: `id`, `kind` (`offline` сейчас; `streaming` принимается схемой и даёт понятную ошибку, пока нет такого бэкенда), `language`, `backend`, `path`, таблица `options`. Поле `source` по умолчанию `local`. Значения `huggingface` и `api` узнаются и завершаются ошибкой «не в этом этапе», чтобы следующий этап дописал загрузчик, а не менял формат. `path` хранится как ввели, `~` раскрывается при чтении.

Новые веса уже известного бэкенда — новая запись, диспетчер не правится. Новый рантайм — новый модуль в `service/backends/`, который сам регистрирует имя. Диспетчер — словарь, не ветки `if` по id моделей. `options` целиком отдаются бэкенду; реестр их не толкует.

`models.example.toml` в репозитории — только комментарий с формой записи, `active` пустой.

## Бэкенд этого этапа

Единственный рабочий бэкенд — `onnx-asr`. Документированный вызов (сигнатура сверена с `loader.py` 0.12.0):

```python
onnx_asr.load_model(
    options["model"],
    path,
    quantization=options.get("quantization"),
    providers=options.get("providers", ["CPUExecutionProvider"]),
)
model.recognize(wav_path)
```

Порядок в `transcribe_file(wav) -> TranscribeResult(text, audio_s, load_s, recognize_s)`:

1. Папка существует и это каталог — иначе ошибка `model_dir_missing` до импорта onnx-asr. Это и есть гарантия «без сети».
2. WAV читается стандартным `wave`: 0 кадров — `audio_empty`. Формат не конвертируем; `recognize` сам принимает PCM_U8/16/24/32 и ресемплирует. Файл этапа 1 из [app/AudioSub/WAVWriter.swift](app/AudioSub/WAVWriter.swift) — PCM16, моно, 16 кГц.
3. `import onnx_asr` лениво, только здесь и в `check --load`. `list`/`use`/`add` без загрузки не платят ~0,8 с холодного импорта onnxruntime.
4. Ошибки `onnx_asr.utils.ModelLoadingError` (например `ModelFileNotFoundError`, `MoreThanOneModelFileFoundError`) отдаются наружу с их текстом под кодом `model_load_failed`: библиотека сама называет недостающий файл, имена файлов в наш код не копируем.

Тайминги идут в JSON-ответ: это данные для решения о постоянном процессе на следующем этапе, а не догадки.

onnx-asr 0.12.0 знает GigaAM v2/v3 CTC и RNN-T, включая `gigaam-v3-e2e-ctc` и `gigaam-v3-e2e-rnnt`, NeMo, Whisper, Vosk, T-one. Имён `gigaam-v4-*` в 0.12.0 нет (проверено по `loader.py`; на сайте документации они уже есть — сайт описывает следующую версию). Папка v4 этим бэкендом не заработает.

Потолок длины в код не зашит: у большинства моделей 20–30 с, WAV этапа — 10 с.

## CLI

Панель вызывает те же команды, отдельного протокола нет. У каждой команды флаг `--json`: одна строка JSON в stdout, человекочитаемый текст без флага.

- `models list` — id, путь, активна ли, `exists` (папка есть и в ней есть `*.onnx`)
- `models use <id>` — меняет только `active`
- `models add --path [--id] --model [--quantization] [--no-load]` — `backend = "onnx-asr"`. Перед записью делает полную проверку (`load_model` офлайн, ~0,4 с): битая папка в реестр не попадает. `id` по умолчанию — имя папки, приведённое к `[a-z0-9-]`. Тот же id и тот же путь — просто `use`; тот же id и другой путь — ошибка `id_exists`. Новая запись становится активной.
- `models check [id] [--load]` — без `--load` только файловая проверка (быстро, для открытия панели); с `--load` — реальная загрузка офлайн
- `transcribe <wav> [--model id]` — без `--model` берётся `active`

Формат ответа:

```json
{"ok": true, "text": "…", "model": "gigaam-v3-e2e-ctc", "audio_s": 9.26, "load_s": 0.37, "recognize_s": 0.10}
{"ok": false, "error": {"code": "model_dir_missing", "message": "Папка не найдена: ~/models/…"}}
```

Код выхода 0 при `ok`, 1 при ошибке. Коды ошибок: `no_active_model`, `unknown_model`, `id_exists`, `model_dir_missing`, `model_load_failed`, `audio_empty`, `not_in_this_stage`, `invalid_registry`. Панель показывает `message`, логику строит по `code`.

## Swift: вызов сервиса

Новый файл `app/AudioSub/ServiceRunner.swift`, не `@MainActor`.

- Исполняемый файл: `<service>/.venv/bin/python`, аргументы `-m service.main … --json`, `currentDirectoryURL` — `<service>`. Нет `.venv/bin/python` — статус «В папке service выполните `uv sync`».
- Окружение: копия текущего плюс `HF_HUB_OFFLINE=1`.
- stdout и stderr читаются параллельно до завершения процесса, а не после `waitUntilExit`: иначе вывод больше буфера пайпа (~64 КБ) подвешивает обе стороны. Ожидание — через `terminationHandler` и `withCheckedThrowingContinuation`, главный поток не блокируется.
- Таймаут 120 с → `terminate()` и ошибка «Сервис не ответил».
- stdout декодируется `Codable`. Если JSON не разобрался, в ошибку идёт последняя строка stderr (traceback Python).
- Hardened runtime не мешает запускать дочерний процесс; sandbox выключен (`ENABLE_APP_SANDBOX = NO`). Python читает WAV из `~/Documents/Subtitles` от имени AudioSub (TCC приписывает доступ ответственному приложению), а AudioSub туда уже пишет.

## Панель меню-бара

Приложение остаётся агентом меню-бара (`LSUIElement` в [app/AudioSub/Info.plist](app/AudioSub/Info.plist)). [app/AudioSub/AudioSubApp.swift](app/AudioSub/AudioSubApp.swift) переводит `MenuBarExtra` на `.menuBarExtraStyle(.window)`: одна колонка `.frame(width: 300)`, системные цвета и шрифты, без отдельного окна настроек.

Состояние — один enum вместо набора флагов, чтобы не было невозможных сочетаний вроде «запись и распознавание одновременно»:

```swift
enum Phase {
    case idle
    case recording(endsAt: Date)
    case transcribing
    case done(text: String, wav: URL)
    case saved(wav: URL, reason: String)   // записано, но модель не готова
    case failed(message: String, canOpenSettings: Bool)
}
```

Сверху вниз:

- Модель. `Picker` по `models list --json`; смена вызывает `models use`. Под ним строка состояния с SF Symbol: `checkmark.circle` «готова», `exclamationmark.triangle` с текстом ошибки. Записей нет — вместо пикера «Модель не выбрана». Список и быстрый `check` обновляются при открытии панели.
- Загрузить. `NSOpenPanel` с `canChooseDirectories = true`, затем `models add --json` (с полной проверкой) и сразу активная. Пока идёт проверка — `ProgressView` в кнопке. Прогресса скачивания нет: скачивания нет.
- Записать 10 с. Одна кнопка. Во время записи — `ProgressView(timerInterval:)` с отсчётом до `endsAt`, затем «Распознавание…»; загрузка и запись недоступны. Источник — выбранный в настройках, по умолчанию ScreenCapture. После записи WAV пишется как сейчас. `transcribe` вызывается, только если `peak > 0` и модель готова; иначе `saved` с путём, запись не теряется.
- Результат. `ScrollView` с `maxHeight` ~180, `Text(text).textSelection(.enabled)`, кнопка «Копировать» (`NSPasteboard`). Ниже мелким шрифтом путь к WAV и `recognize_s`.
- Настройки. Свёрнутый `DisclosureGroup`. Внутри: источник «Системный звук» / «Tap» (`Picker`, `.segmented`); имя модели onnx-asr и квантование `int8`/нет — это параметры для следующего «Загрузить», существующие записи не правятся; папка `service/` и кнопка «Выбрать…». Всё в `@AppStorage`. Кнопка «Открыть настройки» системы — только в `failed(canOpenSettings: true)`, как сейчас.
- «Выйти» внизу (`NSApp.terminate`). У агента без Dock-иконки и окна иначе нет способа закрыть приложение.

Иконка в меню-баре зависит от фазы: `waveform` в покое, `record.circle` во время записи — видно, что идёт захват, даже при закрытой панели.

Две равноправные кнопки записи уходят с главного экрана; tap остаётся переключателем в настройках.

## Тесты

Без весов и без сети. `AUDIOSUB_MODELS` указывает на `tmp_path`, `onnx_asr.load_model` подменяется через `monkeypatch`.

- Реестр: уникальные id, обязательные поля, пустой и неизвестный `active`, неизвестный `backend`, `source = "api"` и `"huggingface"` дают `not_in_this_stage`, `kind = "streaming"` — понятная ошибка.
- Запись: `use` меняет только `active` и сохраняет комментарии; `add` дописывает одну запись; id из папки `"My Model v3"` → `my-model-v3`; повтор того же пути — `use`, другой путь — `id_exists`; при упавшей проверке файл не меняется.
- Бэкенд: существующая папка уходит в `load_model` как локальный каталог с `providers=["CPUExecutionProvider"]`; `providers` из `options` перекрывает дефолт; отсутствующая папка — `model_dir_missing`, и `load_model` не вызывался; WAV из 0 кадров — `audio_empty`.
- CLI: `--json` выдаёт одну строку валидного JSON и код выхода 1 при ошибке; `models list` не импортирует `onnx_asr` (проверка через `sys.modules`).

## Проверка руками

Один раз поставить uv (`brew install uv`) и в `service/` выполнить `uv sync`.

Собрать приложение как в [README.md](README.md) и открыть `AudioSub.app`. В настройках указать папку `service/`. В панели: «Загрузить» → папка с весами → «готова». Включить ролик, «Записать 10 с» → отсчёт → «Распознавание…» → текст, «Копировать» кладёт его в буфер. В настройках переключить источник на Tap и повторить. Без модели запись сохраняет WAV и показывает путь. Отказ в разрешении показывает «Открыть настройки», не «Сохранено». «Выйти» закрывает приложение.

Тот же сценарий из терминала. Для `gigaam-v3-e2e-ctc` с `int8` в папке лежат `v3_e2e_ctc.int8.onnx` и `v3_e2e_ctc_vocab.txt` (репозиторий `istupakov/gigaam-v3-onnx`):

```sh
cd service && uv sync
uv run python -m service.main models add --path ~/models/gigaam-v3-e2e-ctc --model gigaam-v3-e2e-ctc --quantization int8
uv run python -m service.main transcribe ~/Documents/Subtitles/test-sck.wav --json
```

Ориентир с этой машины: 9,3 с речи → `load_s` ≈ 0,4, `recognize_s` ≈ 0,1, пунктуация на месте. Это свойство весов e2e, не каркаса.

## Дальше, не в этом этапе

Автозагрузка Hugging Face с ревизией и SHA256 (у `load_model` есть `revision`; несуществующий `path` он сам превращает в каталог загрузки), `check-updates`, прогресс скачивания на кнопке «Загрузить», потоковый GigaAM-v4 (PyTorch 2.10 и пакет gigaam), живые субтитры вместо ролика на 10 с, передача PCM в сервис без WAV (`recognize` принимает NumPy-массив с `sample_rate`), Silero VAD (`onnx_asr.load_vad`), платный HTTP API как ещё один `backend`, постоянный процесс сервиса — если тайминги из `--json` покажут, что загрузка заметна на фоне живого потока.
