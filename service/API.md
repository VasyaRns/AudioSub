# HTTP API сервиса

Процесс `service.main serve` слушает WebSocket и HTTP на `127.0.0.1`. Порт сокета — `--port`, порт HTTP — `--http-port`. Приложение само выбирает свободный HTTP-порт и передаёт его сервису. В строке готовности (флаг `--json`):

```json
{"ok": true, "port": 12345, "http_port": 12346, "model": "gigaam-v3-e2e-ctc"}
```

Если задан `AUDIOSUB_TOKEN`, каждый запрос несёт заголовок `Authorization: Bearer <токен>`. Без токена HTTP открыт. Чужой или пустой токен — `401`.

Успешный ответ — тело ниже, без обёртки `ok`. Ошибка:

```json
{"ok": false, "error": {"code": "query_empty", "message": "Пустой запрос"}}
```

Коды: `query_empty`, `invalid_date`, `invalid_days`, `not_found`, `unauthorized`, `index_failed`, `library_unreadable`, `fts_unavailable`, `invalid_settings`. Неизвестный адрес — `404` `not_found`.

База `~/Library/Application Support/Subtitles/index.db` (в тестах `AUDIOSUB_INDEX`) — кэш. Тексты лежат в `~/Documents/Subtitles` (`AUDIOSUB_SUBTITLES`), если в настройках не выбрана другая папка. Сессия — файл `YYYY-MM-DD_HH-mm` с расширением из `format` (`md` по умолчанию, ещё `txt` и `srt`). `id` — имя без расширения. `started_at` берётся из имени файла, локальное время без пояса: `2026-12-10T10:52:00`. Первая строка `# название` — это `name`. Если её нет, у `txt` именем становится штамп `ГГГГ-ММ-ДД ЧЧ:ММ`, иначе `name` равен `id`.

Индексатор сверяет папку с базой по пути, `mtime` и размеру при старте и перед `/sessions`, `/sessions/{id}`, `/search` и `/stats`. Новое и изменённое перечитывается, удалённое и переименованное пропадает без перезапуска процесса.

Пока файл пишет сам сервис, миллисекунды, `latency_ms` и `model_id` сохраняются: отпечаток файла обновляется в той же операции, и индексатор его не перечитывает. После удаления базы всё собирается из markdown заново, и этого в файле нет: `start_ms` и `end_ms` становятся расстоянием от `started_at` до секунды в скобках, `latency_ms` и `model_id` — `null`. Чужое изменение файла перечитывает сессию целиком и ту же точность теряет. Модель в markdown не пишется.

Живая фраза дописывается так: `[HH:MM:SS] текст` и `fsync`. Часы строки — начало сессии плюс смещение начала речи, обрезанное до секунды. В базе `start_ms` и `end_ms` — миллисекунды от начала звука сессии, без этой обрезки. `latency_ms` — от закрытия фразы сегментатором до готового текста. `n` фразы начинается с 1.

Кадр WebSocket с готовой фразой: `{"id","start","end","text"}`. Пока речь не закрыта паузой, тот же `id` приходит с `"partial": true` — промежуточная гипотеза. В файл и базу она не пишется, следующая гипотеза её заменяет. Финал без `partial` фиксирует фразу и увеличивает `id`. Гипотеза пересчитывается не чаще `partial_interval_ms` нового звука и только если предыдущий проход уже закончился.

## GET /health

Базу не перечитывает.

```json
{
  "permission": null,
  "audio": true,
  "level_db": -18.4,
  "model_loaded": true,
  "model_id": "gigaam-v3-e2e-ctc",
  "disk_free_bytes": 312000000000,
  "version": "0.1.0",
  "cpu_percent": 6.2,
  "memory_bytes": 1288490188
}
```

`permission` всегда `null`: разрешение на запись есть у приложения, не у процесса сервиса. `audio` — по сокету пришёл PCM за последние 2 секунды. `level_db` — уровень этого PCM в dBFS, одна цифра после запятой, иначе `null`. `model_loaded` истинен, пока HTTP поднят: модель грузится до строки готовности. `disk_free_bytes` — свободно на томе папки субтитров. `cpu_percent` и `memory_bytes` — этот процесс; если `ps` не ответил, оба поля `null`.

## GET /settings

Файл `~/Library/Application Support/Subtitles/settings.json` (`AUDIOSUB_SETTINGS` в тестах). Если файла нет, ответ — значения по умолчанию, файл не создаётся.

```json
{
  "application_ids": [],
  "audio_source": "system",
  "folder": "",
  "format": "md",
  "glossary": [{"from": "ну", "to": ""}],
  "hotkey": {"key_code": 1, "modifiers": 2304},
  "launch_at_login": false,
  "offline": false,
  "partial_interval_ms": 320,
  "pause_ms": 250,
  "pause_on_silence": true,
  "prevent_sleep": true,
  "retention_days": null,
  "subtitle_font_size": 22,
  "subtitle_lines": 2,
  "subtitle_opacity": 0.7,
  "vad_threshold": 0.5
}
```

`audio_source` — `system` или `applications`. `format` — `md`, `txt` или `srt`: новые сессии пишутся с этим расширением. Уже лежащий в эту минуту файл не меняет расширение. `folder` пустой — это `~/Documents/Subtitles`. `AUDIOSUB_SUBTITLES` сильнее поля. `retention_days` — `null` (никогда), `7`, `30` или `90`: при сверке папки более старые файлы сессий удаляются. `pause_on_silence` откладывает файл до первой фразы. `vad_threshold` от 0.15 до 0.85, `pause_ms` от 160 до 800 (по умолчанию 250, тишина до финала) и `partial_interval_ms` — 0 или от 160 до 2000 (по умолчанию 320, шаг гипотезы; 0 выключает гипотезы). Все три читаются в начале подключения. `glossary` применяется к гипотезе и к финалу до файла, базы и кадра WebSocket: граница слова, без регистра; пустое `to` убирает слово. `hotkey` — `null` или `{"key_code", "modifiers"}` (Carbon: `modifiers` 2304 — ⌘⌥). Модель здесь не хранится, её выбирает `POST /models/use`.

## PUT /settings

Тело — JSON-объект. Переданные известные поля заменяют текущие, остальные остаются. Неизвестные поля игнорируются. Ответ — весь документ после записи. Кривое поле — `400` `invalid_settings`, файл не меняется. Новая папка подхватывается сразу, если сессия не пишется; иначе — когда она закончится. После записи папка сверяется с базой, и срабатывает автоудаление.

## GET /sessions?from=&to=

`from` и `to` необязательны, формат `YYYY-MM-DD`, границы включительно, сравнение по локальной дате `started_at`. Пустые параметры означают «без границы». Новые сессии сверху.

```json
[
  {
    "id": "2026-12-10_10-52",
    "name": "Разговор про приложение",
    "started_at": "2026-12-10T10:52:00",
    "duration_s": 754,
    "phrases": 12,
    "words": 340,
    "model_id": "gigaam-v3-e2e-ctc",
    "active": false
  }
]
```

`active` — у сессии открыт WebSocket. После падения процесса флаг сам становится ложным, колонки в базе нет. `duration_s` — целые секунды от `started_at` до `ended_at`, паузы входят. У сессии, собранной из файла, `ended_at` — время последней фразы.

## GET /sessions/{id}

```json
{
  "session": {
    "id": "2026-12-10_10-52",
    "name": "Разговор про приложение",
    "started_at": "2026-12-10T10:52:00",
    "duration_s": 30,
    "phrases": 2,
    "words": 14,
    "model_id": null,
    "active": false
  },
  "phrases": [
    {
      "n": 1,
      "ts": "2026-12-10T10:52:00",
      "start_ms": 120,
      "end_ms": 3480,
      "text": "текст фразы"
    }
  ]
}
```

`ts` — та же секунда, что в скобках markdown. `latency_ms` здесь нет, он нужен только статистике. Неизвестный `id` — `404`.

## GET /sessions/{id}/raw

Тело — байты файла, `Content-Type: text/markdown; charset=utf-8`. Это не JSON. Нет файла — `404` и JSON-ошибка.

## GET /search?q=

Только ссылки. Сколько раз слово встретилось внутри фразы, считает приложение по тексту `phrases`, чтобы число было одно.

```json
[
  {"session_id": "2026-12-10_10-52", "phrase_ns": [1, 2]},
  {"session_id": "2026-12-10_10-31", "phrase_ns": [1]}
]
```

Запрос режется на слова. Каждое ищется как префикс токена без учёта регистра: `приложе` находит `приложение` и `Приложение`, но не `неприложение` и не середину слова `ложе`. Несколько слов соединяются через `AND` и должны лежать в одной фразе. Сессии идут по `started_at` вниз, номера фраз — вверх. Пустой или пробельный `q` — `400` `query_empty`. Одни знаки препинания — пустой массив, не ошибка.

## GET /stats?days=7

`days` по умолчанию 7, целое от 1 до 366. Иначе `400` `invalid_days`.

```json
{
  "today": {"duration_s": 5040, "phrases": 312, "words": 4820, "sessions": 4},
  "yesterday": {"duration_s": 3960, "phrases": 200, "words": 3100, "sessions": 3},
  "days": [
    {"date": "2026-12-04", "duration_s": 0, "phrases": 0, "words": 0, "sessions": 0}
  ],
  "latency_ms": {"p50": 1400, "p95": 2100}
}
```

`today` и `yesterday` — локальные сутки по `started_at`, не по концу сессии. `days` — ровно `days` дат, кончая сегодняшней, старые слева. Пустого дня в ряду нет: у него нули. Сессия целиком попадает в день своего `started_at`.

`p50` и `p95` считаются по фразам этого ряда (не по «вчера», если `days` равно 1), у которых `latency_ms` не `null`. Метод — nearest rank: индекс `ceil(p / 100 * n) - 1` в отсортированном списке. Нет таких фраз — оба поля `null`. Одна фраза — `p50` и `p95` равны ей. Для `1..100` это `50` и `95`.

## Модели

`serve --offline` (или `AUDIOSUB_OFFLINE=1`) запрещает любые запросы к Hugging Face: `/models/inspect`, `/models/download` и `/models/check-updates` отвечают `400` `offline` и сокет не открывают. Ручная папка (`models import`) сеть не использует.

Ссылка — `huggingface.co/<владелец>/<репозиторий>` или с `/tree/<ревизия>`. Карточка Hub: `GET /api/models/<repo>?blobs=true` (с ревизией — `/revision/<ревизия>`). Поле `token` в теле, если оно есть, уходит в `Authorization: Bearer` и подменяет Связку ключей. Если поля нет, сервис читает токен командой `security find-generic-password -s AudioSub -a huggingface -w`. Публичный репозиторий живёт и без токена. `401`/`403` — `hub_unauthorized`.

Качаются только `.onnx`, `.json`, `.txt`, `.yaml`, `.yml`, `.model`. `.py`, `.pkl` и `.bin` не запрашиваются. Клиент не библиотека `huggingface_hub` и флага `trust_remote_code` не передаёт. Формат — имена файлов против шаблонов onnx-asr для GigaAM v2, v3 и v4 (CTC и RNN-T, предпочтительно int8, e2e раньше raw). Ссылка `ai-sage/GigaAM-v4` (safetensors и `modeling_gigaam.py`, без ONNX) не скачивается: проверка и закачка идут в `istupakov/gigaam-v4-onnx`, ветки `ctc`/`rnnt`/`ssl` туда не переносятся. Если и в ONNX-репозитории нет подходящих файлов, `supported: false` и ничего не качается.

## POST /models/inspect

Тело: `{"url": "https://huggingface.co/istupakov/gigaam-v3-onnx", "token": ""}`.

```json
{
  "repo": "istupakov/gigaam-v3-onnx",
  "revision": "322c3b29492673eb7d0b434bfa9dfb8653e34d02",
  "license": "mit",
  "noncommercial": false,
  "supported": true,
  "format": "GigaAM CTC (INT8)",
  "message": "Формат поддерживается: GigaAM CTC (INT8)",
  "files": [{"name": "v3_e2e_ctc.int8.onnx", "size": 224893347, "sha256": "…"}],
  "size_bytes": 224895489,
  "file_count": 3
}
```

`noncommercial` истинен для лицензий с `nc` или «non-commercial». Неподдерживаемый формат: `supported: false`, `message` объясняет почему, `files` — что лежит в репозитории.

## POST /models/download

Тело: `{"url", "revision", "token"}`. `revision` необязательна. Если формат не поддержан, это обычный JSON `400` `unsupported_format`, поток не открывается. Иначе ответ `text/event-stream`:

```
data: {"event": "progress", "received": 1000, "total": 5000, "file": "v3_e2e_ctc.int8.onnx"}

data: {"event": "done", "id": "gigaam-v3-onnx", "path": "…", "name": "GigaAM v3 · e2e CTC"}
```

Ошибка внутри потока: `{"event": "error", "code", "message"}`. Перед закачкой свободное место сравнивается с суммой файлов плюс 64 МиБ (`no_space`). Уже скачанный кусок лежит как `.part`, следующий запрос шлёт `Range`. SHA256 берётся из LFS (`lfs.sha256`); без LFS проверяется только размер. Обрыв соединения или `Отмена` ставит флаг, цикл чтения останавливается, в реестр модель не пишется. Успех дописывает запись `source = "huggingface"` с `revision`, `repo` и `url`. Активной она становится, только если активной ещё не было.

## GET /models

`{"active", "models": [...]}`. У каждой модели есть поля реестра плюс `name`, `quantization`, `size_bytes` (сумма файлов в папке), `speed` (если записан в реестре, иначе `null`), `update`, `license`, `source`, `revision`, `repo`.

## POST /models/use

Тело: `{"id"}`. Ответ: `{"active"}`.

## DELETE /models/{id}

Снимает запись. Каталог удаляется, только если он внутри `…/AudioSub/models/`. Папка, выбранная вручную, остаётся на диске.

## POST /models/check-updates

Тело можно не присылать. Для каждой модели с `source = "huggingface"` запрашивается SHA той же ревизии (`ref` или ветка по умолчанию) и сравнивается с записанным. Файлы не качаются. Ответ: `{"models": [{"id", "revision", "remote", "update"}]}`. Флаг `update` сохраняется в реестре, его показывает GET /models.
