import os
import re
import shutil
from dataclasses import dataclass
from pathlib import Path

import tomlkit
from tomlkit.items import Table

from service.backends import BACKENDS
from service.errors import ServiceError

REQUIRED_FIELDS = ("kind", "language", "backend", "path")
# `api` по-прежнему не реализован. `huggingface` — уже скачанная папка: сеть при распознавании не нужна.
DEFERRED_SOURCES = ("api",)
KNOWN_SOURCES = ("local", "huggingface")
KNOWN_KINDS = ("offline", "streaming")


@dataclass(frozen=True)
class ModelEntry:
    id: str
    kind: str
    language: str
    backend: str
    path: str
    options: dict
    source: str = "local"
    name: str = ""
    revision: str = ""
    ref: str = ""
    repo: str = ""
    url: str = ""
    license: str = ""
    noncommercial: bool = False
    update: bool = False
    speed: int | None = None

    def resolved_path(self) -> Path:
        return Path(self.path).expanduser()


def models_directory() -> Path:
    """Куда сервис кладёт скачанные репозитории. Рядом с models.toml, не внутри чужой папки."""
    return models_path().parent / "models"


def models_path() -> Path:
    override = os.environ.get("AUDIOSUB_MODELS")
    if override:
        return Path(override).expanduser()
    return Path.home() / "Library" / "Application Support" / "AudioSub" / "models.toml"


def slug_id(name: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")
    if not slug:
        raise ServiceError("invalid_registry", f"Не удалось получить id из «{name}». Укажите --id")
    return slug


def load_document() -> tomlkit.TOMLDocument:
    path = models_path()
    if not path.exists():
        document = tomlkit.document()
        document.add("active", "")
        return document
    try:
        return tomlkit.parse(path.read_text(encoding="utf-8"))
    except Exception as error:
        raise ServiceError("invalid_registry", f"Не удалось прочитать реестр: {error}") from error


def save_document(document: tomlkit.TOMLDocument) -> None:
    path = models_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(".toml.tmp")
    temporary.write_text(tomlkit.dumps(document), encoding="utf-8")
    temporary.replace(path)


def read_registry(document: tomlkit.TOMLDocument) -> tuple[str, dict[str, ModelEntry]]:
    raw_models = document.get("models", tomlkit.table())
    if not isinstance(raw_models, dict):
        raise ServiceError("invalid_registry", "Поле models должно быть таблицей")
    entries: dict[str, ModelEntry] = {}
    for model_id, raw in raw_models.items():
        entries[str(model_id)] = _entry(str(model_id), raw)
    active = document.get("active", "")
    if active is None:
        active = ""
    if not isinstance(active, str):
        raise ServiceError("invalid_registry", "Поле active должно быть строкой")
    if active and active not in entries:
        raise ServiceError("invalid_registry", f"Неизвестная активная модель: {active}")
    return active, entries


def active_entry(model_id: str | None = None) -> tuple[str, ModelEntry]:
    active, entries = read_registry(load_document())
    chosen = model_id or active
    if not chosen:
        raise ServiceError("no_active_model", "Модель не выбрана")
    entry = entries.get(chosen)
    if entry is None:
        raise ServiceError("unknown_model", f"Нет модели «{chosen}»")
    return chosen, entry


def files_present(entry: ModelEntry) -> bool:
    directory = entry.resolved_path()
    return directory.is_dir() and any(directory.glob("*.onnx"))


def list_models() -> dict:
    active, entries = read_registry(load_document())
    return {
        "ok": True,
        "active": active,
        "models": [
            {
                "id": entry.id,
                "path": entry.path,
                "active": entry.id == active,
                "exists": files_present(entry),
                "kind": entry.kind,
                "backend": entry.backend,
                "language": entry.language,
                "name": entry.name or None,
                "quantization": _quantization(entry),
                "size_bytes": _directory_size(entry),
                "speed": entry.speed,
                "update": entry.update,
                "license": entry.license or None,
                "source": entry.source,
                "revision": entry.revision or None,
                "repo": entry.repo or None,
            }
            for entry in entries.values()
        ],
    }


def use_model(model_id: str) -> dict:
    document = load_document()
    _, entries = read_registry(document)
    if model_id not in entries:
        raise ServiceError("unknown_model", f"Нет модели «{model_id}»")
    document["active"] = model_id
    save_document(document)
    return {"ok": True, "active": model_id}


def add_model(path: str, model: str, model_id: str | None, quantization: str | None, no_load: bool) -> dict:
    return save_model(
        path=path,
        model=model,
        model_id=model_id,
        quantization=quantization,
        load=not no_load,
        activate=True,
    )


def save_model(
    *,
    path: str,
    model: str,
    model_id: str | None,
    quantization: str | None,
    kind: str = "offline",
    language: str = "ru",
    name: str = "",
    source: str = "local",
    revision: str = "",
    ref: str = "",
    repo: str = "",
    url: str = "",
    license_name: str = "",
    noncommercial: bool = False,
    load: bool = True,
    activate: bool = True,
    overwrite: bool = False,
) -> dict:
    document = load_document()
    _, entries = read_registry(document)
    chosen_id = model_id or slug_id(Path(path).name)
    if chosen_id in entries:
        if not _same_path(entries[chosen_id].path, path):
            raise ServiceError("id_exists", f"Модель «{chosen_id}» уже есть с другим путём")
        if not overwrite:
            if activate or not document.get("active"):
                document["active"] = chosen_id
                save_document(document)
            return {"ok": True, "id": chosen_id, "active": document.get("active") or chosen_id, "reused": True}

    options: dict = {"model": model}
    if quantization:
        options["quantization"] = quantization
    entry = ModelEntry(
        id=chosen_id,
        kind=kind,
        language=language,
        backend="onnx-asr",
        path=path,
        options=options,
        source=source,
    )
    if load:
        BACKENDS["onnx-asr"].load(entry)

    models = document.get("models")
    if not isinstance(models, Table):
        models = tomlkit.table()
        document["models"] = models
    table = tomlkit.table()
    table.add("kind", kind)
    table.add("language", language)
    table.add("backend", "onnx-asr")
    table.add("path", path)
    if source != "local":
        table.add("source", source)
    if name:
        table.add("name", name)
    if revision:
        table.add("revision", revision)
    if ref:
        table.add("ref", ref)
    if repo:
        table.add("repo", repo)
    if url:
        table.add("url", url)
    if license_name:
        table.add("license", license_name)
    if noncommercial:
        table.add("noncommercial", True)
    if source != "local":
        table.add("update", False)
    options_table = tomlkit.table()
    options_table.add("model", model)
    if quantization:
        options_table.add("quantization", quantization)
    table.add("options", options_table)
    if chosen_id in models:
        del models[chosen_id]
    models.add(chosen_id, table)
    if activate or not document.get("active"):
        document["active"] = chosen_id
    save_document(document)
    return {"ok": True, "id": chosen_id, "active": document.get("active", ""), "reused": False}


def delete_model(model_id: str) -> dict:
    document = load_document()
    active, entries = read_registry(document)
    if model_id not in entries:
        raise ServiceError("unknown_model", f"Нет модели «{model_id}»")
    entry = entries[model_id]
    models = document.get("models")
    if isinstance(models, Table) and model_id in models:
        del models[model_id]
    if active == model_id:
        document["active"] = ""
    save_document(document)
    removed = _remove_managed(entry.resolved_path())
    return {"id": model_id, "files_removed": removed}


def set_update_flags(flags: dict[str, bool]) -> None:
    if not flags:
        return
    document = load_document()
    read_registry(document)
    models = document.get("models")
    if not isinstance(models, Table):
        return
    changed = False
    for model_id, update in flags.items():
        table = models.get(model_id)
        if not isinstance(table, Table):
            continue
        if bool(table.get("update", False)) == update:
            continue
        table["update"] = update
        changed = True
    if changed:
        save_document(document)


def _entry(model_id: str, raw) -> ModelEntry:
    if not isinstance(raw, dict):
        raise ServiceError("invalid_registry", f"Запись «{model_id}» должна быть таблицей")
    for field in REQUIRED_FIELDS:
        value = raw.get(field)
        if not isinstance(value, str) or not value:
            raise ServiceError("invalid_registry", f"В записи «{model_id}» нет поля {field}")
    source = raw.get("source", "local")
    if not isinstance(source, str) or not source:
        raise ServiceError("invalid_registry", f"В записи «{model_id}» пустой source")
    if source in DEFERRED_SOURCES:
        raise ServiceError("not_in_this_stage", f"Источник «{source}» не в этом этапе")
    if source not in KNOWN_SOURCES:
        raise ServiceError("invalid_registry", f"Неизвестный source «{source}» у «{model_id}»")
    kind = raw["kind"]
    if kind not in KNOWN_KINDS:
        raise ServiceError("invalid_registry", f"Неизвестный kind «{kind}» у «{model_id}»")
    backend = raw["backend"]
    if backend not in BACKENDS:
        raise ServiceError("invalid_registry", f"Неизвестный backend: {backend}")
    options = raw.get("options", {})
    if options is None:
        options = {}
    if not isinstance(options, dict):
        raise ServiceError("invalid_registry", f"options у «{model_id}» должны быть таблицей")
    return ModelEntry(
        id=model_id,
        kind=kind,
        language=raw["language"],
        backend=backend,
        path=raw["path"],
        options={str(key): _plain(value) for key, value in options.items()},
        source=source,
        name=_optional_str(raw, "name", model_id),
        revision=_optional_str(raw, "revision", model_id),
        ref=_optional_str(raw, "ref", model_id),
        repo=_optional_str(raw, "repo", model_id),
        url=_optional_str(raw, "url", model_id),
        license=_optional_str(raw, "license", model_id),
        noncommercial=_optional_bool(raw, "noncommercial", model_id),
        update=_optional_bool(raw, "update", model_id),
        speed=_optional_int(raw, "speed", model_id),
    )


def _plain(value):
    if isinstance(value, dict):
        return {str(key): _plain(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_plain(item) for item in value]
    return value


def _same_path(stored: str, given: str) -> bool:
    return Path(stored).expanduser().resolve() == Path(given).expanduser().resolve()


def _quantization(entry: ModelEntry) -> str | None:
    value = entry.options.get("quantization")
    if isinstance(value, str) and value:
        return value
    return None


def _directory_size(entry: ModelEntry) -> int | None:
    directory = entry.resolved_path()
    if not directory.is_dir():
        return None
    total = 0
    for item in directory.iterdir():
        if item.is_file():
            total += item.stat().st_size
    return total


def _remove_managed(directory: Path) -> bool:
    """Чужую папку, выбранную вручную, не удаляем — только запись в реестре."""
    root = models_directory().resolve()
    try:
        resolved = directory.resolve()
    except OSError:
        return False
    if not resolved.is_relative_to(root):
        return False
    shutil.rmtree(resolved, ignore_errors=True)
    return True


def _optional_str(raw: dict, key: str, model_id: str) -> str:
    if key not in raw or raw.get(key) is None:
        return ""
    value = raw.get(key)
    if not isinstance(value, str):
        raise ServiceError("invalid_registry", f"Поле {key} у «{model_id}» должно быть строкой")
    return value


def _optional_bool(raw: dict, key: str, model_id: str) -> bool:
    if key not in raw or raw.get(key) is None:
        return False
    value = raw.get(key)
    if not isinstance(value, bool):
        raise ServiceError("invalid_registry", f"Поле {key} у «{model_id}» должно быть да или нет")
    return value


def _optional_int(raw: dict, key: str, model_id: str) -> int | None:
    if key not in raw or raw.get(key) is None:
        return None
    value = raw.get(key)
    if isinstance(value, bool) or not isinstance(value, int | float) or int(value) != value:
        raise ServiceError("invalid_registry", f"Поле {key} у «{model_id}» должно быть целым числом")
    return int(value)
