# Целевая архитектура AudioSub

Ниже цель, как она записана на этапе 0. Что из неё уже в коде на 17 декабря 2026 — в `FINAL_REPORT.md`. Фразы вроде «до этапа 3 синглтон остаётся» описывают порядок работы, не сегодняшний код.

Цель — разрезать уже существующие обязанности, а не поставить каркас из пустых папок. Каталог из постановки задачи — карта на несколько этапов. Папка появляется в том коммите, в котором в неё кладётся код.

Контракт `service/API.md` и кадр WebSocket не входят в эту цель. Их меняет только отдельный план миграции, которого сейчас нет.

## Слои

Зависимости идут только вниз.

```text
App (сборка объектов, окна, меню-бар)
  → Features (экраны и сценарии)
    → Domain (фаза, правила фразы, форматы истории)
      → Infrastructure (захват, сокет, процесс, HTTP, диск, установка)
        → Platform (AppKit, ScreenCaptureKit, SMAppService)
```

Domain не импортирует SwiftUI, AppKit, ScreenCaptureKit и `URLSession`. Infrastructure не показывает окна и не читает `@Published` экрана.

Практическое следствие: `SubtitleLines` и `HistoryFormat` уже годятся в Domain, у них нет UI. `ScreenCaptureAudioSource` остаётся Infrastructure. `CaptureModel` распадается на координатор (Features/Recording) и вызовы сервисов, а не переезжает целиком в Domain.

## Модули и кто они есть сейчас

Один Xcode-таргет `AudioSub`. Отдельные Swift-пакеты не заводим: внутренние типы и так видят друг друга, а второй пакет потребует публичный API и сломает `private`.

| Модуль | Что делает | Чем является сейчас | Когда |
| --- | --- | --- | --- |
| `AppCompositionRoot` | Создаёт процесс, захват, сокет, координатор и отдаёт их в `AudioSubApp` | Конструктор `CaptureModel.init` | Этап 3 |
| `RecordingCoordinator` | start / stop / quit и смена фазы | Методы `CaptureModel` `start`, `stop`, `quit`, `stopLive` | Этап 2 |
| `RecordingPhase` | Допустимые переходы | `enum Phase` | Этап 2, имя можно оставить `Phase` |
| `AudioCaptureService` | Старт и стоп ScreenCaptureKit, PCM наружу | `ScreenCaptureAudioSource` | Этап 3, переименование не обязательно |
| `TranscriptionClient` | Кадры, `end`, JSON субтитров, выброшенные секунды | `SubtitleSocket` + `AudioRelay` | Этап 3 |
| `ServiceProcessManager` | Порты, `serve`, перезапуск, сверка `build` | `SubtitleServer` + кусок `CaptureModel.ensureService` | Этап 3 |
| `InstallationService` | uv, VAD, модель, SHA | `Installer` | Этап 3, файл уже отдельный |
| `SettingsStore` | Документ настроек | `AppSettings` | Этап 3, синглтон уходит последним в этом этапе |
| Design tokens | Цвета и отступы из `AGENTS.md` | `Palette` | Этап 5 |

`RecordingCoordinator` не вызывает `SCStream` и не собирает HTTP-запрос. `AudioCaptureService` не знает про фазу и про Python. `ServiceProcessManager` не ставит `phase = .live`. `Installer` не вызывается из цикла захвата.

## Состояние записи

Оставляем один тип фазы. Производные `isRecording` и `canStop` считаются из него, как сейчас.

Соответствие именам из постановки, без переименования в коде до этапа 2:

| Сейчас | В постановке | Смысл |
| --- | --- | --- |
| `idle` | `idle` и `completed` | Записи нет. Отдельного `completed` нет: после стопа снова `idle` |
| `installing` | нет прямого аналога | Установка, не сессия звука |
| `startingLive` | `preparing` / `starting` | Ждём сокет и первый кадр захвата |
| `live` | `recording` | Звук идёт |
| `restarting` | нет | Процесс умер, захват жив |
| `stopping` | `stopping` | Хвост ещё пишется |
| `failed` | `failed` | Текст и флаг «открыть настройки» |

Флаги `startCancelled`, `liveFailure`, `restartAfterStop` входят в таблицу переходов тестом. Пока тест не фиксирует текущее поведение, флаги не прячем внутрь нового типа.

Противоречие «идёт запись, а сессии нет» сейчас выражено честно: `pause_on_silence` откладывает файл до первой фразы, фаза при этом `.live`. Это не баг состояния. Менять его нельзя: так описано в `service/API.md`.

## Dependency Injection

Сборка — обычный инициализатор в `AppCompositionRoot`, без контейнера и без `Any`.

```swift
@MainActor
final class AppCompositionRoot {
    let recording: RecordingCoordinator
    init() {
        let process = ServiceProcessManager()
        let capture = ScreenCaptureAudioSource()
        recording = RecordingCoordinator(process: process, capture: capture)
    }
}
```

Это направление этапа 3, не код этого документа. До этапа 3 `AppSettings.shared` остаётся: его читают панель, настройки и хоткей. Второй параллельный источник настроек не заводим.

Протоколы появляются там, где тест подменяет границу: захват (чтобы не звать ScreenCaptureKit) и процесс (чтобы не звать `Process`). Для `HistoryFormat` протокол не нужен.

## Ошибки

Пользовательская ошибка по-прежнему `ServiceFailure` и `AudioCaptureError`. Координатор кладёт текст в `.failed`. `try?` на пути старт/стоп заменяется на этот текст. `try?` «файла настроек нет» остаётся: отсутствие файла — штатный дефолт.

`URL(string:)!` на адресе сокета заменяется на `ServiceFailure` в этапе 4.

## Асинхронность

- UI и смена фазы: `@MainActor`.
- Очередь ScreenCaptureKit остаётся `DispatchQueue(label: "app.audiosub.sck")`. API `addStreamOutput` её требует. Заменять на `Task.detached` нельзя: колбэк приходит не из Swift Concurrency.
- Кадр в сокет уходит копией с этой очереди. Общее изменяемое состояние сокета к этапу 4 либо под одним замком с явным комментарием, либо в actor, если проверка Strict Concurrency покажет гонку. Actor на `URLSessionWebSocketTask` целиком не натягиваем.
- `stop` и `quit` отменяют задачи старта и наблюдения и вызывают `finish()` сокета, чтобы ушёл `end` и хвост фразы.
- Номер `connection` сохраняется: колбэк старого процесса молчит.

Strict Concurrency включается в этапе 4 отдельным коммитом, раньше языкового режима Swift 6.

## Жизненный цикл записи

1. Меню вызывает `start`.
2. Координатор проверяет модель и источник. При пустом списке приложений фаза `.failed`, захват не стартует.
3. Менеджер процесса даёт уже поднятый HTTP или стартует `serve`.
4. Сокет открывается, реле цепляется к сокету.
5. Захват стартует. Ошибка разрешения → `.failed` и кнопка настроек.
6. Фаза `.live`, оверлей показывается.
7. `stop` в `.live` переводит в `.stopping`, шлёт `end`, ждёт хвост, гасит захват, фаза `.idle`. Процесс `serve` остаётся: дашборд ходит в HTTP.
8. `stop` в `.startingLive` ставит отмену. После текущего `await` захват не остаётся включённым.
9. Падение процесса в `.live` → `.restarting`, звук не отцепляется насовсем, новый сокет с новым `connection`.
10. `quit` делает стоп, гасит процесс и вызывает `NSApp.terminate`.

## Swift и Python

Swift не импортирует Python. Граница:

- процесс `service.main serve` на `127.0.0.1`;
- WebSocket: бинарные кадры PCM16 30 мс, текстовый `end`, ответы JSON;
- HTTP из `service/API.md`.

Python остаётся пакетом `service` на uv. Зеркало слоёв Swift (`application/`, `domain/`, `infrastructure/` плюс `requirements.txt`) не делаем: импорты тестов и `python -m service.main` завязаны на плоские имена, а `uv_build` кладёт в колесо то, что лежит в `src/service/`.

Разрешённый разрез Python (этап 6): `index.py` на журнал, разбор текста и здоровье, старые имена реэкспортируются из `service.index`. `server.py` теряет чистые функции фильтра только если кадр и порядок сообщений остаются. `hub.py`, `registry.py`, `api.py` уже про одну задачу, их по папкам не раскладываем.

## Диаграммы

### 1. Общая архитектура

```mermaid
flowchart TD
  menu[MenuBar и окно]
  coord[RecordingCoordinator]
  phase[Phase]
  capture[ScreenCaptureAudioSource]
  socket[SubtitleSocket]
  process[SubtitleServer]
  http[ServiceAPI]
  files[Файлы субтитров]
  py[service.main serve]

  menu --> coord
  coord --> phase
  coord --> capture
  coord --> socket
  coord --> process
  menu --> http
  http --> py
  socket --> py
  process --> py
  py --> files
  http --> files
```

### 2. Audio pipeline

```mermaid
flowchart LR
  sck[ScreenCaptureKit]
  pcm[PCM16 16 кГц моно]
  frames[Кадры 30 мс очередь 100]
  ws[WebSocket 127.0.0.1]
  vad[Silero VAD]
  asr[GigaAM ONNX]
  out[JSON partial или final]
  ui[Оверлей и панель]

  sck --> pcm --> frames --> ws --> vad --> asr --> out --> ui
```

Очередь клиента выбрасывает старые кадры. Очередь сервера из 8 фраз перестаёт читать сокет. Новый ящик между ними не добавляется.

### 3. Swift и Python

```mermaid
sequenceDiagram
  participant App
  participant Proc as Python serve
  participant WS as WebSocket
  participant HTTP

  App->>Proc: старт процесса порты и токен
  Proc-->>App: JSON готовности port http_port model
  App->>WS: PCM и затем текст end
  WS-->>App: id start end text partial
  App->>HTTP: health settings sessions search models
  HTTP-->>App: тела из service/API.md
```

### 4. Жизненный цикл записи

```mermaid
stateDiagram-v2
  [*] --> idle
  idle --> installing: нет окружения
  installing --> idle: установка кончилась
  idle --> failed: нет модели или приложений
  failed --> idle: пользователь ушёл с ошибки
  idle --> startingLive: start
  startingLive --> idle: stop отменил старт
  startingLive --> failed: разрешение или сервис
  startingLive --> live: захват пошёл
  live --> stopping: stop
  stopping --> idle: хвост дописан
  stopping --> failed: хвост не дописан
  live --> restarting: процесс умер
  restarting --> live: новый сокет
  restarting --> idle: stop
  live --> failed: захват остановился
```

`installing` не является сессией звука. `restarting` не гасит файл текущей минуты.

### 5. Зависимости модулей

```mermaid
flowchart TD
  app[App]
  rec[Features Recording]
  hist[Features History]
  set[Features Settings]
  sub[Features Subtitles]
  dom[Domain Phase HistoryFormat SubtitleLines]
  cap[Infrastructure Capture]
  net[Infrastructure Socket и HTTP]
  proc[Infrastructure Process]
  inst[Infrastructure Install]
  plat[Platform AppKit и ScreenCaptureKit]

  app --> rec
  app --> hist
  app --> set
  app --> sub
  rec --> dom
  hist --> dom
  sub --> dom
  set --> dom
  rec --> cap
  rec --> net
  rec --> proc
  rec --> inst
  cap --> plat
  sub --> plat
  hist --> net
  set --> net
```

Domain ни к чему из нижней строки не стреляет.

## Что сознательно не делаем

- Пустые каталоги `Core/`, `UseCases/`, `Repositories/`, `Export/`, `AudioProcessing/` в этапе 0 и 1. Отдельного конвертера нет: `pcm16` остаётся рядом с захватом, пока его не понадобится подменить в тесте.
- DI-контейнер, service locator, `Any`.
- Общие менеджеры «на всё».
- `requirements.txt` рядом с uv.
- Смена кадра субтитра, порта, полей `/settings`, формата имени сессии.
- Включение App Sandbox и notarization без отдельного решения.
