"""Hugging Face Hub: проверка репозитория и закачка файлов модели.

Сеть только здесь и только по явному запросу. `huggingface_hub` не используется:
процесс сервиса запускается с `HF_HUB_OFFLINE=1`, а `trust_remote_code` этому клиенту передать некуда.
Качаются только данные onnx-asr. Код репозитория (`.py`) и pickle (`.pkl`, `.bin`) не запрашиваются.
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import threading
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

from service.errors import ServiceError
from service.registry import models_directory, save_model, slug_id

HUB = "https://huggingface.co"
ALLOWED = {".onnx", ".json", ".txt", ".yaml", ".yml", ".model"}
FORBIDDEN = {".py", ".pkl", ".bin"}
# Запас сверх суммы файлов: том не должен закончиться на последнем мегабайте.
DISK_MARGIN = 64 * 1024 * 1024
CHUNK = 256 * 1024
USER_AGENT = "audiosub/0.1.0"
KEYCHAIN_SERVICE = "AudioSub"
KEYCHAIN_ACCOUNT = "huggingface"

# Имена — контракт onnx-asr (`model_specs._file_patterns`): `?` в шаблоне библиотеки это один символ,
# поэтому int8 выглядит как `v4_ctc.int8.onnx`. Чужой ONNX (model.int8.onnx, safetensors) сюда не попадает.
# v4: один CTC-граф на обе головы, словарь разный; RNN-T делит энкодер, у e2e свои decoder и joint.
SPECS = (
    ("gigaam-v4-e2e-ctc", "GigaAM v4 · e2e CTC", "GigaAM CTC", ("v4_ctc*.onnx",), "v4_ctc_e2e_vocab.txt"),
    (
        "gigaam-v4-e2e-rnnt",
        "GigaAM v4 · e2e RNN-T",
        "GigaAM RNN-T",
        ("v4_rnnt_encoder*.onnx", "v4_rnnt_e2e_decoder*.onnx", "v4_rnnt_e2e_joint*.onnx"),
        "v4_rnnt_e2e_vocab.txt",
    ),
    ("gigaam-v4-ctc", "GigaAM v4 · CTC", "GigaAM CTC", ("v4_ctc*.onnx",), "v4_ctc_vocab.txt"),
    (
        "gigaam-v4-rnnt",
        "GigaAM v4 · RNN-T",
        "GigaAM RNN-T",
        ("v4_rnnt_encoder*.onnx", "v4_rnnt_decoder*.onnx", "v4_rnnt_joint*.onnx"),
        "v4_rnnt_vocab.txt",
    ),
    ("gigaam-v3-e2e-ctc", "GigaAM v3 · e2e CTC", "GigaAM CTC", ("v3_e2e_ctc*.onnx",), "v3_e2e_ctc_vocab.txt"),
    (
        "gigaam-v3-e2e-rnnt",
        "GigaAM v3 · e2e RNN-T",
        "GigaAM RNN-T",
        ("v3_e2e_rnnt_encoder*.onnx", "v3_e2e_rnnt_decoder*.onnx", "v3_e2e_rnnt_joint*.onnx"),
        "v3_e2e_rnnt_vocab.txt",
    ),
    ("gigaam-v3-ctc", "GigaAM v3 · CTC", "GigaAM CTC", ("v3_ctc*.onnx",), "v3_vocab.txt"),
    (
        "gigaam-v3-rnnt",
        "GigaAM v3 · RNN-T",
        "GigaAM RNN-T",
        ("v3_rnnt_encoder*.onnx", "v3_rnnt_decoder*.onnx", "v3_rnnt_joint*.onnx"),
        "v3_vocab.txt",
    ),
    ("gigaam-v2-ctc", "GigaAM v2 · CTC", "GigaAM CTC", ("v2_ctc*.onnx",), "v2_vocab.txt"),
    (
        "gigaam-v2-rnnt",
        "GigaAM v2 · RNN-T",
        "GigaAM RNN-T",
        ("v2_rnnt_encoder*.onnx", "v2_rnnt_decoder*.onnx", "v2_rnnt_joint*.onnx"),
        "v2_vocab.txt",
    ),
    (
        "gigaam-multilingual-large-ctc",
        "GigaAM · CTC",
        "GigaAM CTC",
        ("multilingual_large_ctc*.onnx",),
        "multilingual_vocab.txt",
    ),
    ("gigaam-multilingual-ctc", "GigaAM · CTC", "GigaAM CTC", ("multilingual*_ctc*.onnx",), "multilingual_vocab.txt"),
)

# Карточка ai-sage/GigaAM-v4 — это веса и modeling_gigaam.py, не ONNX. Резолвер onnx-asr
# качает istupakov/gigaam-v4-onnx. Ветки ctc/rnnt/ssl есть только у torch-репозитория.
ONNX_ALIASES = {"ai-sage/gigaam-v4": "istupakov/gigaam-v4-onnx"}
ALIAS_NOTE = (
    "В ai-sage/GigaAM-v4 нет файлов ONNX, только веса и код. "
    "Проверяется istupakov/gigaam-v4-onnx. .py, .pkl и .bin не скачиваются."
)

# Хвост после репозитория (`/blob/…`, лишний путь) отбрасывается. `?` и `#` срезаются раньше,
# иначе они становятся частью имени: у шаблона нет отдельного конца репозитория.
_URL = re.compile(
    r"^(?:https?://)?(?:www\.)?huggingface\.co/([^/]+)/([^/]+?)(?:\.git)?(?:/tree/([^/]+))?(?:/.*)?$",
    re.IGNORECASE,
)


@dataclass(frozen=True)
class RemoteFile:
    name: str
    size: int
    sha256: str | None = None


@dataclass
class Inspection:
    repo: str
    url: str
    revision: str
    ref: str
    license: str
    noncommercial: bool
    language: str
    supported: bool
    message: str
    files: list[RemoteFile]
    size_bytes: int
    file_count: int
    model: str = ""
    name: str = ""
    label: str = ""
    quantization: str | None = None
    kind: str = "offline"
    download: list[RemoteFile] = field(default_factory=list)

    def payload(self) -> dict:
        return {
            "repo": self.repo,
            "url": self.url,
            "revision": self.revision,
            "ref": self.ref,
            "license": self.license,
            "noncommercial": self.noncommercial,
            "language": self.language,
            "supported": self.supported,
            "format": self.label or None,
            "message": self.message,
            "backend": "onnx-asr" if self.supported else None,
            "model": self.model or None,
            "name": self.name or None,
            "quantization": self.quantization,
            "kind": self.kind if self.supported else None,
            "files": [{"name": item.name, "size": item.size, "sha256": item.sha256} for item in self.files],
            "size_bytes": self.size_bytes,
            "file_count": self.file_count,
        }


Progress = Callable[[int, int, str], None]
Opener = Callable[[str, dict[str, str]], "Body"]


class Body:
    """Ответ HTTP. `status` и `headers.get` есть и у urllib, и у подмены в тестах."""

    def __init__(self, status: int, headers, read: Callable[[int], bytes], close: Callable[[], None]) -> None:
        self.status = status
        self.headers = headers
        self._read = read
        self._close = close

    def read(self, size: int) -> bytes:
        return self._read(size)

    def close(self) -> None:
        self._close()


def parse_url(value: str) -> tuple[str, str]:
    text = _clean_url(value)
    match = _URL.match(text)
    if match is None:
        raise ServiceError(
            "invalid_url",
            "Нужна ссылка huggingface.co/владелец/репозиторий (можно с /tree/ревизия)",
        )
    owner, name, ref = match.group(1), match.group(2), match.group(3) or ""
    if owner.lower() in {"datasets", "spaces", "docs"}:
        raise ServiceError("invalid_url", "Нужна ссылка на модель, не на датасет и не на Space")
    return f"{owner}/{name}", ref


def _clean_url(value: str) -> str:
    """Первая строка без невидимых символов, кавычек и хвоста `?…` / `#…`.

    Поле в приложении однострочное: вставка из браузера часто несёт перевод строки и текст
    ниже, на экране видна только ссылка, а разбор видит весь буфер и отказывает.
    """

    line = re.split(r"\r\n|\r|\n|\u2028|\u2029", value, maxsplit=1)[0]
    visible = "".join(ch for ch in line if unicodedata.category(ch) not in {"Cf", "Cc"})
    text = visible.strip().strip("`'\"<>")
    return text.split("#", 1)[0].split("?", 1)[0].strip()


def quantization_of(name: str) -> str | None:
    base = Path(name).name
    if not base.endswith(".onnx"):
        return None
    body = base[: -len(".onnx")]
    if body.endswith(".int8"):
        return "int8"
    if "." in body:
        return "other"
    return None


def match_format(files: list[RemoteFile]) -> tuple[str, str, str, str | None, list[RemoteFile]] | None:
    """Первое полное совпадение. int8 предпочтительнее полного fp32, e2e CTC — раньше RNN-T."""
    by_quant = ("int8", None)
    for model, title, label, onnx_globs, vocab_glob in SPECS:
        for quant in by_quant:
            chosen = _pick(files, onnx_globs, vocab_glob, quant)
            if chosen is None:
                continue
            config = _config(files)
            if config is not None:
                chosen.append(config)
            text = f"{label} ({quant.upper()})" if quant else label
            return model, title, text, quant, chosen
    return None


def keychain_token() -> str | None:
    try:
        completed = subprocess.run(
            ["security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT, "-w"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if completed.returncode != 0:
        return None
    token = completed.stdout.strip()
    return token or None


def disk_free(path: Path) -> int:
    return shutil.disk_usage(path).free


def check_updates(hub: "Hub", token: str | None = None) -> dict:
    """Сравнивает SHA ревизии с Hub и только ставит флаг. Файлы не качает."""
    from service.registry import load_document, read_registry, set_update_flags

    _, entries = read_registry(load_document())
    pending = [
        entry for entry in entries.values() if entry.source == "huggingface" and entry.repo and entry.revision
    ]
    if not pending:
        return {"models": []}
    flags: dict[str, bool] = {}
    rows = []
    for entry in pending:
        remote = hub.revision_sha(entry.repo, entry.ref, token)
        update = remote != entry.revision
        flags[entry.id] = update
        rows.append({"id": entry.id, "revision": entry.revision, "remote": remote, "update": update})
    set_update_flags(flags)
    return {"models": rows}


def import_folder(path: str) -> dict:
    """Ручная папка. Hub не вызывается: формат виден по именам файлов на диске."""
    directory = Path(path).expanduser()
    if not directory.is_dir():
        raise ServiceError("model_dir_missing", f"Папка не найдена: {directory}")
    files = [
        RemoteFile(item.name, item.stat().st_size)
        for item in directory.iterdir()
        if item.is_file() and not item.name.startswith(".")
    ]
    found = match_format(files)
    if found is None:
        raise ServiceError("unsupported_format", _unsupported(files))
    model, title, _, quant, _ = found
    return save_model(
        path=str(directory),
        model=model,
        model_id=slug_id(directory.name),
        quantization=quant,
        name=title,
        language="ru",
        load=True,
        activate=True,
    )


class Hub:
    def __init__(
        self,
        *,
        offline: bool = False,
        opener: Opener | None = None,
        token_reader: Callable[[], str | None] | None = None,
    ) -> None:
        self.offline = offline
        self.opener = opener or _urllib_open
        self.token_reader = token_reader or keychain_token

    def inspect(self, url: str, revision: str | None = None, token: str | None = None) -> Inspection:
        repo, ref = parse_url(url)
        note = ""
        if ONNX_ALIASES.get(repo.lower()):
            repo = ONNX_ALIASES[repo.lower()]
            ref = ""
            note = ALIAS_NOTE
        elif revision:
            ref = revision
        self._online()
        payload = self._json(self._api(repo, ref), self._auth(token))
        sha = payload.get("sha")
        if not isinstance(sha, str) or not sha:
            raise ServiceError("hub_failed", "Hugging Face не прислал SHA ревизии")
        siblings = _siblings(payload)
        license_name = _license(payload)
        language = _language(payload)
        found = match_format(siblings)
        shown = found[4] if found is not None else siblings
        if found is None:
            message = _unsupported(siblings)
            model = title = label = ""
            quant = None
            download: list[RemoteFile] = []
            supported = False
        else:
            model, title, label, quant, download = found
            message = f"Формат поддерживается: {label}"
            supported = True
        if note:
            message = f"{note} {message}"
        return Inspection(
            repo=repo,
            url=f"{HUB}/{repo}",
            revision=sha,
            ref=ref,
            license=license_name,
            noncommercial=_noncommercial(license_name),
            language=language or "ru",
            supported=supported,
            message=message,
            files=shown,
            size_bytes=sum(item.size for item in shown),
            file_count=len(shown),
            model=model,
            name=title,
            label=label,
            quantization=quant,
            download=download,
        )

    def revision_sha(self, repo: str, ref: str, token: str | None = None) -> str:
        self._online()
        payload = self._json(self._api(repo, ref), self._auth(token))
        sha = payload.get("sha")
        if not isinstance(sha, str) or not sha:
            raise ServiceError("hub_failed", f"Hugging Face не прислал SHA для {repo}")
        return sha

    def download(
        self,
        inspection: Inspection,
        *,
        cancel: threading.Event,
        on_progress: Progress,
        token: str | None = None,
    ) -> Path:
        if not inspection.supported:
            raise ServiceError("unsupported_format", inspection.message)
        auth = self._auth(token)
        _guard_files(inspection.download)
        destination = models_directory() / slug_id(inspection.repo.split("/", 1)[1])
        destination.mkdir(parents=True, exist_ok=True)
        needed = sum(item.size for item in inspection.download)
        free = disk_free(destination)
        if free < needed + DISK_MARGIN:
            raise ServiceError(
                "no_space",
                f"Не хватает места: нужно около {_mb(needed)}, свободно {_mb(free)}",
            )
        received = 0
        total = needed
        for item in inspection.download:
            if cancel.is_set():
                raise ServiceError("cancelled", "Загрузка отменена")
            target = destination / Path(item.name).name
            received = _fetch_file(
                self,
                inspection,
                item,
                target,
                received,
                total,
                cancel,
                on_progress,
                auth,
            )
        on_progress(total, total, "")
        return destination

    def _online(self) -> None:
        if self.offline:
            raise ServiceError("offline", "Офлайн-режим: запросы к Hugging Face отключены")

    def _api(self, repo: str, ref: str) -> str:
        quoted = urllib.parse.quote(repo, safe="/")
        if ref:
            revision = urllib.parse.quote(ref, safe="")
            return f"{HUB}/api/models/{quoted}/revision/{revision}?blobs=true"
        return f"{HUB}/api/models/{quoted}?blobs=true"

    def _auth(self, override: str | None) -> str | None:
        # Пустая строка — токена нет, Связку ключей не трогаем. None — прочитать её.
        if override is not None:
            return override.strip() or None
        return self.token_reader()

    def _json(self, url: str, token: str | None) -> dict:
        body = self._request(url, {}, token)
        try:
            chunks: list[bytes] = []
            while True:
                chunk = body.read(1024 * 1024)
                if not chunk:
                    break
                chunks.append(chunk)
            data = b"".join(chunks)
        finally:
            body.close()
        if body.status == 401 or body.status == 403:
            raise ServiceError(
                "hub_unauthorized",
                "Закрытый репозиторий. Укажите токен Hugging Face в настройках",
            )
        if body.status == 404:
            raise ServiceError("not_found", "Репозиторий не найден")
        if body.status != 200:
            raise ServiceError("hub_failed", f"Hugging Face ответил {body.status}")
        try:
            payload = json.loads(data.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise ServiceError("hub_failed", "Hugging Face прислал не JSON") from error
        if not isinstance(payload, dict):
            raise ServiceError("hub_failed", "Hugging Face прислал не объект")
        return payload

    def _request(self, url: str, headers: dict[str, str], token: str | None) -> Body:
        merged = {"User-Agent": USER_AGENT, "Accept": "application/json"}
        if token:
            merged["Authorization"] = f"Bearer {token}"
        merged.update(headers)
        try:
            return self.opener(url, merged)
        except TimeoutError as error:
            raise ServiceError("hub_failed", "Hugging Face не ответил вовремя") from error
        except OSError as error:
            raise ServiceError("hub_failed", f"Нет связи с Hugging Face: {error}") from error

    def resolve_url(self, inspection: Inspection, name: str) -> str:
        quoted_repo = urllib.parse.quote(inspection.repo, safe="/")
        quoted_rev = urllib.parse.quote(inspection.revision, safe="")
        quoted_file = urllib.parse.quote(name, safe="/")
        return f"{HUB}/{quoted_repo}/resolve/{quoted_rev}/{quoted_file}"


def _fetch_file(
    hub: Hub,
    inspection: Inspection,
    item: RemoteFile,
    target: Path,
    received: int,
    total: int,
    cancel: threading.Event,
    on_progress: Progress,
    token: str | None,
) -> int:
    if _already(target, item):
        received += item.size
        on_progress(received, total, target.name)
        return received
    part = target.with_name(target.name + ".part")
    existing = part.stat().st_size if part.is_file() else 0
    if existing > item.size:
        part.unlink(missing_ok=True)
        existing = 0
    if existing == item.size and item.size > 0 and _sha_ok(part, item.sha256):
        os.replace(part, target)
        received += item.size
        on_progress(received, total, target.name)
        return received
    headers = {}
    if 0 < existing < item.size:
        headers["Range"] = f"bytes={existing}-"
    response = hub._request(hub.resolve_url(inspection, item.name), headers, token)
    try:
        if response.status == 401 or response.status == 403:
            raise ServiceError(
                "hub_unauthorized",
                "Закрытый репозиторий. Укажите токен Hugging Face в настройках",
            )
        if response.status not in (200, 206):
            raise ServiceError("hub_failed", f"Файл {item.name}: Hugging Face ответил {response.status}")
        mode = "ab" if response.status == 206 and existing else "wb"
        if mode == "wb":
            existing = 0
        got = existing
        with part.open(mode) as handle:
            while True:
                if cancel.is_set():
                    raise ServiceError("cancelled", "Загрузка отменена")
                chunk = response.read(CHUNK)
                if not chunk:
                    break
                handle.write(chunk)
                got += len(chunk)
                on_progress(received + got, total, target.name)
    finally:
        response.close()
    if item.size and got != item.size:
        part.unlink(missing_ok=True)
        raise ServiceError("checksum", f"Размер {target.name} не совпал: {got} вместо {item.size}")
    if not _sha_ok(part, item.sha256):
        part.unlink(missing_ok=True)
        raise ServiceError("checksum", f"SHA256 не совпал: {target.name}")
    os.replace(part, target)
    return received + (item.size or got)


def _already(target: Path, item: RemoteFile) -> bool:
    if not target.is_file():
        return False
    if item.size and target.stat().st_size != item.size:
        return False
    return _sha_ok(target, item.sha256)


def _sha_ok(path: Path, expected: str | None) -> bool:
    if not expected:
        return True
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest() == expected.lower()


def _pick(
    files: list[RemoteFile], globs: tuple[str, ...], vocab_glob: str, quant: str | None
) -> list[RemoteFile] | None:
    chosen: list[RemoteFile] = []
    for pattern in globs:
        hits = [item for item in files if Path(item.name).match(pattern) and quantization_of(item.name) == quant]
        if len(hits) != 1:
            return None
        chosen.append(hits[0])
    vocab = [item for item in files if Path(item.name).match(vocab_glob)]
    if len(vocab) != 1:
        return None
    chosen.append(vocab[0])
    return chosen


def _config(files: list[RemoteFile]) -> RemoteFile | None:
    exact = [item for item in files if item.name == "config.json"]
    if len(exact) == 1:
        return exact[0]
    nested = [item for item in files if Path(item.name).name == "config.json"]
    if len(nested) == 1:
        return nested[0]
    return None


def _siblings(payload: dict) -> list[RemoteFile]:
    raw = payload.get("siblings")
    if not isinstance(raw, list):
        raise ServiceError("hub_failed", "Hugging Face не прислал список файлов")
    files: list[RemoteFile] = []
    for item in raw:
        if not isinstance(item, dict):
            continue
        name = item.get("rfilename")
        if not isinstance(name, str) or not name or name.endswith("/"):
            continue
        size = item.get("size")
        lfs = item.get("lfs") if isinstance(item.get("lfs"), dict) else {}
        if not isinstance(size, int):
            size = lfs.get("size") if isinstance(lfs.get("size"), int) else 0
        sha = lfs.get("sha256") if isinstance(lfs.get("sha256"), str) else None
        files.append(RemoteFile(name, size, sha))
    return files


def _license(payload: dict) -> str:
    card = payload.get("cardData") if isinstance(payload.get("cardData"), dict) else {}
    license_name = card.get("license") if isinstance(card, dict) else None
    if isinstance(license_name, str) and license_name.strip():
        return license_name.strip()
    for tag in payload.get("tags") or []:
        if isinstance(tag, str) and tag.startswith("license:") and tag.split(":", 1)[1]:
            return tag.split(":", 1)[1]
    return ""


def _language(payload: dict) -> str:
    card = payload.get("cardData") if isinstance(payload.get("cardData"), dict) else {}
    languages = card.get("language") if isinstance(card, dict) else None
    if isinstance(languages, str) and languages.strip():
        return languages.strip()
    if isinstance(languages, list):
        items = [item.strip() for item in languages if isinstance(item, str) and item.strip()]
        return "+".join(items)
    return ""


def _noncommercial(license_name: str) -> bool:
    parts = set(license_name.lower().replace("_", "-").split("-"))
    text = license_name.lower()
    return "nc" in parts or "noncommercial" in text or "non-commercial" in text


def _unsupported(files: list[RemoteFile]) -> str:
    onnx = [item.name for item in files if item.name.endswith(".onnx")]
    if onnx:
        return (
            "Формат не поддерживается: файлы ONNX не совпадают с моделями GigaAM в onnx-asr. "
            "Ничего не скачано."
        )
    return (
        "Формат не поддерживается: в репозитории нет файлов ONNX для onnx-asr. "
        "Сервис не скачивает .py, .pkl и .bin. Ничего не скачано."
    )


def _guard_files(files: list[RemoteFile]) -> None:
    basenames: set[str] = set()
    for item in files:
        path = Path(item.name)
        if path.is_absolute() or ".." in path.parts:
            raise ServiceError("hub_failed", f"Некорректное имя файла: {item.name}")
        suffix = path.suffix.lower()
        if suffix in FORBIDDEN or suffix not in ALLOWED:
            raise ServiceError("unsupported_format", f"Файл {item.name} скачивать нельзя")
        if path.name in basenames:
            raise ServiceError("hub_failed", f"Два файла с именем {path.name}")
        basenames.add(path.name)


def _mb(size: int) -> str:
    return f"{max(1, round(size / 1_000_000))} МБ" if size >= 1_000_000 else f"{size} Б"


def _urllib_open(url: str, headers: dict[str, str]) -> Body:
    request = urllib.request.Request(url, headers=headers)
    try:
        response = urllib.request.urlopen(request, timeout=60)  # noqa: S310 — адрес собран из разобранной ссылки Hub
    except urllib.error.HTTPError as error:
        response = error
    return Body(response.status, response.headers, response.read, response.close)

