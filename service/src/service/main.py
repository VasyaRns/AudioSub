import argparse
import json
import os
import sys
import threading
from pathlib import Path

from service.backends import BACKENDS
from service.errors import ServiceError
from service.hub import import_folder
from service.registry import active_entry, add_model, files_present, list_models, use_model


def main(argv: list[str] | None = None) -> int:
    parser = _parser()
    args = parser.parse_args(argv)
    if os.environ.get("AUDIOSUB_EXIT_WITH_STDIN") == "1":
        _exit_with_parent()
    try:
        if args.command == "serve":
            return _serve(args)
        payload = _dispatch(args)
    except ServiceError as error:
        _emit({"ok": False, "error": {"code": error.code, "message": error.message}}, args.json)
        return 1
    _emit(payload, args.json)
    return 0 if payload.get("ok", True) else 1


def _dispatch(args: argparse.Namespace) -> dict:
    if args.command == "models" and args.models_command == "list":
        return list_models()
    if args.command == "models" and args.models_command == "use":
        return use_model(args.id)
    if args.command == "models" and args.models_command == "add":
        return add_model(args.path, args.model, args.id, args.quantization, args.no_load)
    if args.command == "models" and args.models_command == "import":
        return import_folder(args.path)
    if args.command == "models" and args.models_command == "check":
        return _check(args.id, args.load)
    if args.command == "transcribe":
        return _transcribe(args.wav, args.model)
    raise ServiceError("invalid_registry", "Неизвестная команда")


def _check(model_id: str | None, load: bool) -> dict:
    chosen, entry = active_entry(model_id)
    if load:
        _require_offline(entry)
        BACKENDS[entry.backend].load(entry)
        ready = True
    else:
        ready = files_present(entry)
    if not ready:
        directory = entry.resolved_path()
        if directory.is_dir():
            message = f"В папке нет файлов модели: {directory}"
        else:
            message = f"Папка не найдена: {directory}"
        return {
            "ok": False,
            "id": chosen,
            "exists": False,
            "error": {"code": "model_dir_missing", "message": message},
        }
    return {"ok": True, "id": chosen, "exists": True}


def _transcribe(wav: str, model_id: str | None) -> dict:
    chosen, entry = active_entry(model_id)
    _require_offline(entry)
    result = BACKENDS[entry.backend].transcribe_file(entry, Path(wav))
    return {
        "ok": True,
        "text": result.text,
        "model": chosen,
        "audio_s": round(result.audio_s, 3),
        "load_s": round(result.load_s, 3),
        "recognize_s": round(result.recognize_s, 3),
    }


def _serve(args: argparse.Namespace) -> int:
    import asyncio

    from service import server
    from service.vad import SileroVad

    if not 0 <= args.port <= 65535:
        raise ServiceError("invalid_port", f"Порт вне диапазона 0–65535: {args.port}")
    if not 0 <= args.http_port <= 65535:
        raise ServiceError("invalid_port", f"Порт вне диапазона 0–65535: {args.http_port}")
    max_phrase_s = server.DEFAULT_MAX_PHRASE_S if args.max_phrase is None else args.max_phrase
    if max_phrase_s <= 0:
        raise ServiceError("invalid_max_phrase", "--max-phrase должен быть больше нуля")
    chosen, entry = active_entry(args.model)
    _require_offline(entry)
    offline = args.offline or os.environ.get("AUDIOSUB_OFFLINE") == "1"
    vad_file = Path(args.vad).expanduser() if args.vad else server.vad_path()
    SileroVad(vad_file, trace=args.debug)
    if args.debug:
        from service.freshness import enable

        enable()
    recognize, timed = BACKENDS[entry.backend].stream_recognizers(entry)

    from service.index import Journal, database_path, folder_path
    from service.settings import SettingsStore, settings_path

    store = SettingsStore(settings_path())
    stored = store.load()
    offline = offline or stored["offline"]
    folder = folder_path()
    if not os.environ.get("AUDIOSUB_SUBTITLES"):
        chosen_folder = stored["folder"].strip()
        if chosen_folder:
            folder = Path(chosen_folder).expanduser()
    journal = Journal(folder, database_path(), chosen)
    journal.bind(store)
    journal.open()

    def ready(port: int) -> None:
        _emit({"ok": True, "port": port, "http_port": args.http_port, "model": chosen}, args.json)
        sys.stdout.flush()

    try:
        asyncio.run(
            server.run(
                args.port,
                recognize,
                lambda: SileroVad(vad_file, trace=args.debug),
                max_phrase_s=max_phrase_s,
                on_ready=ready,
                exit_with_stdin=args.exit_with_stdin,
                token=os.environ.get("AUDIOSUB_TOKEN") or None,
                journal=journal,
                http_port=args.http_port,
                timed=timed,
                offline=offline,
                settings=store,
                debug=args.debug,
            )
        )
    except OSError as error:
        raise ServiceError("server_failed", f"Сервер не запустился: {error}") from error
    except KeyboardInterrupt:
        pass
    return 0


def _exit_with_parent() -> None:
    """Приложение держит stdin открытым; EOF значит, что оно умерло и ответ читать некому."""

    def watch() -> None:
        # os.read, а не sys.stdin: буферизованный поток держит замок, и на выходе интерпретатор падает с abort.
        while os.read(0, 4096):
            pass
        os._exit(1)

    threading.Thread(target=watch, daemon=True).start()


def _require_offline(entry) -> None:
    if entry.kind != "offline":
        raise ServiceError("not_in_this_stage", "Потоковое распознавание не в этом этапе")
    if entry.source == "api":
        raise ServiceError("not_in_this_stage", f"Источник «{entry.source}» не в этом этапе")


def _emit(payload: dict, as_json: bool) -> None:
    if as_json:
        print(json.dumps(payload, ensure_ascii=False))
        return
    if not payload.get("ok", True):
        error = payload.get("error") or {}
        print(error.get("message", "Ошибка"), file=sys.stderr)
        return
    if "text" in payload:
        print(payload["text"])
        return
    if "port" in payload:
        http_port = payload.get("http_port")
        if http_port is None:
            print(f"ws://127.0.0.1:{payload['port']}  модель {payload['model']}")
        else:
            print(f"ws://127.0.0.1:{payload['port']}  http://127.0.0.1:{http_port}  модель {payload['model']}")
        return
    if "models" in payload:
        if not payload["models"]:
            print("Моделей нет")
            return
        for model in payload["models"]:
            mark = "*" if model["active"] else " "
            state = "готова" if model["exists"] else "нет файлов"
            print(f"{mark} {model['id']}  {model['path']}  {state}")
        return
    if "active" in payload:
        print(payload["active"])
        return
    if "id" in payload:
        print(payload["id"])


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="service.main")
    commands = parser.add_subparsers(dest="command", required=True)

    models = commands.add_parser("models")
    model_commands = models.add_subparsers(dest="models_command", required=True)

    listing = model_commands.add_parser("list")
    _json_flag(listing)

    use = model_commands.add_parser("use")
    use.add_argument("id")
    _json_flag(use)

    add = model_commands.add_parser("add")
    add.add_argument("--path", required=True)
    add.add_argument("--id", default=None)
    add.add_argument("--model", required=True)
    add.add_argument("--quantization", default=None)
    add.add_argument("--no-load", action="store_true")
    _json_flag(add)

    imported = model_commands.add_parser("import")
    imported.add_argument("--path", required=True)
    _json_flag(imported)

    check = model_commands.add_parser("check")
    check.add_argument("id", nargs="?")
    check.add_argument("--load", action="store_true")
    _json_flag(check)

    transcribe = commands.add_parser("transcribe")
    transcribe.add_argument("wav")
    transcribe.add_argument("--model", default=None)
    _json_flag(transcribe)

    serve = commands.add_parser("serve")
    serve.add_argument("--port", type=int, required=True)
    serve.add_argument("--http-port", type=int, required=True)
    serve.add_argument("--model", default=None)
    serve.add_argument("--vad", default=None)
    serve.add_argument("--max-phrase", type=float, default=None)
    serve.add_argument("--exit-with-stdin", action="store_true")
    serve.add_argument("--offline", action="store_true")
    serve.add_argument("--debug", action="store_true")
    _json_flag(serve)
    return parser


def _json_flag(parser: argparse.ArgumentParser) -> None:
    # Только на конечной команде: тот же флаг у родителя argparse затирает значением по умолчанию.
    parser.add_argument("--json", action="store_true")


if __name__ == "__main__":
    sys.exit(main())
