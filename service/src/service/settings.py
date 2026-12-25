"""Один JSON настроек. Приложение читает его через GET/PUT /settings."""

import json
import os
import re
from pathlib import Path

from service.errors import ServiceError

# ⌘⌥S: kVK_ANSI_S и cmdKey | optionKey. Те же числа регистрирует приложение.
DEFAULT_HOTKEY = {"key_code": 1, "modifiers": 2304}
_FORMATS = ("md", "txt", "srt")
_SOURCES = ("system", "applications")
_RETENTION = (7, 30, 90)


def settings_path() -> Path:
    override = os.environ.get("AUDIOSUB_SETTINGS")
    if override:
        return Path(override).expanduser()
    return Path.home() / "Library" / "Application Support" / "Subtitles" / "settings.json"


def defaults() -> dict:
    return {
        "audio_source": "system",
        "application_ids": [],
        "prevent_sleep": True,
        "pause_on_silence": True,
        # Финал короче 0,4 с или короче двух символов не пишется в файл и базу, в сокет уходит.
        # Короткий латинский шум (до двух слов и шести букв) не уходит никуда, кроме термина из глоссария.
        "drop_short_phrases": True,
        "hotkey": dict(DEFAULT_HOTKEY),
        "vad_threshold": 0.5,
        # Тишина до финала и шаг промежуточной гипотезы. Читаются при новом WebSocket.
        "pause_ms": 250,
        "partial_interval_ms": 500,
        "glossary": [],
        "folder": "",
        "format": "md",
        "retention_days": None,
        "subtitle_font_size": 30,
        "subtitle_opacity": 0.78,
        "subtitle_lines": 2,
        "subtitle_width": 50,
        "subtitle_fit": False,
        "subtitle_sys_color": "#FFFFFF",
        "subtitle_mic_color": "#9FE8C7",
        "subtitle_background": "#000000",
        "subtitle_collapse_s": 6,
        "subtitle_autohide": False,
        "subtitle_autohide_s": 4,
        "subtitle_text_opacity": 1.0,
        "microphone_enabled": False,
        "offline": False,
        "launch_at_login": False,
    }


def apply_glossary(text: str, rules: list) -> str:
    """Замена по границе слова, без учёта регистра. Пустая замена забирает слово и запятую за ним."""

    pairs: list[tuple[str, str]] = []
    for rule in rules:
        if not isinstance(rule, dict):
            continue
        source = rule.get("from")
        replacement = rule.get("to")
        if not isinstance(source, str) or not isinstance(replacement, str):
            continue
        source = source.strip()
        if source:
            pairs.append((source, replacement))
    pairs.sort(key=lambda item: len(item[0]), reverse=True)
    for source, replacement in pairs:
        if replacement == "":
            pattern = re.compile(rf"(?<!\w){re.escape(source)}(?!\w)\s*,?\s*", re.IGNORECASE)
            text = pattern.sub(" ", text)
        else:
            pattern = re.compile(rf"(?<!\w){re.escape(source)}(?!\w)", re.IGNORECASE)
            text = pattern.sub(lambda _match, value=replacement: value, text)
    return " ".join(text.split())


class SettingsStore:
    def __init__(self, path: Path) -> None:
        self.path = path.expanduser()

    def load(self) -> dict:
        document = defaults()
        if not self.path.is_file():
            return document
        try:
            loaded = json.loads(self.path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return document
        if not isinstance(loaded, dict):
            return document
        for key, value in loaded.items():
            if key not in document:
                continue
            try:
                document[key] = _field(key, value)
            except ServiceError:
                continue
        return document

    def update(self, patch: dict) -> dict:
        if not isinstance(patch, dict):
            raise ServiceError("invalid_settings", "Нужен JSON-объект")
        document = self.load()
        for key, value in patch.items():
            if key not in document:
                continue
            document[key] = _field(key, value)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        payload = json.dumps(document, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        temporary = self.path.with_suffix(".json.tmp")
        temporary.write_text(payload, encoding="utf-8")
        os.replace(temporary, self.path)
        return document


def _field(key: str, value):
    if key == "audio_source":
        if value not in _SOURCES:
            raise ServiceError("invalid_settings", "Источник звука: system или applications")
        return value
    if key == "format":
        if value not in _FORMATS:
            raise ServiceError("invalid_settings", "Формат: md, txt или srt")
        return value
    if key in (
        "prevent_sleep",
        "pause_on_silence",
        "offline",
        "launch_at_login",
        "subtitle_fit",
        "drop_short_phrases",
        "microphone_enabled",
        "subtitle_autohide",
    ):
        if not isinstance(value, bool):
            raise ServiceError("invalid_settings", f"{key} должен быть true или false")
        return value
    if key == "vad_threshold":
        return _number(key, value, 0.15, 0.85)
    if key == "pause_ms":
        return int(_number(key, value, 160, 800))
    if key == "partial_interval_ms":
        # 0 выключает гипотезы по ходу речи: в сокет уходит только финал после паузы.
        # Короче 500 мс шаг не бывает: иначе на длинной фразе гипотезы встают в очередь.
        if value == 0:
            return 0
        return int(_number(key, value, 500, 2000))
    if key == "subtitle_font_size":
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise ServiceError("invalid_settings", "subtitle_font_size должен быть числом")
        number = float(value)
        if number != number or number < 0 or number > 10000:
            raise ServiceError("invalid_settings", "subtitle_font_size должен быть числом")
        # Старый файл с 14…40 читается и зажимается в 18…50.
        return float(min(50, max(18, round(number))))
    if key == "subtitle_opacity":
        return _number(key, value, 0, 1)
    if key == "subtitle_text_opacity":
        return _number(key, value, 0, 1)
    if key == "subtitle_lines":
        if value not in (1, 2, 3, 4, 5, 6):
            raise ServiceError("invalid_settings", "Максимум строк: 1, 2, 3, 4, 5 или 6")
        return value
    if key in ("subtitle_sys_color", "subtitle_mic_color", "subtitle_background"):
        if not isinstance(value, str) or re.fullmatch(r"#[0-9A-Fa-f]{6}", value) is None:
            raise ServiceError("invalid_settings", f"{key} должен быть цветом #RRGGBB")
        return value
    if key in ("subtitle_collapse_s", "subtitle_autohide_s"):
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise ServiceError("invalid_settings", f"{key} должен быть числом")
        number = float(value)
        if number != int(number) or not 1 <= int(number) <= 30:
            raise ServiceError("invalid_settings", f"{key} должен быть целым от 1 до 30")
        return int(number)
    if key == "subtitle_width":
        number = _number(key, value, 30, 80)
        if number != int(number):
            raise ServiceError("invalid_settings", "Ширина окна: целое число от 30 до 80")
        return int(number)
    if key == "retention_days":
        if value is None:
            return None
        if value not in _RETENTION:
            raise ServiceError("invalid_settings", "Автоудаление: никогда, 7, 30 или 90 дней")
        return value
    if key == "folder":
        if not isinstance(value, str) or "\n" in value or "\x00" in value or len(value) > 1024:
            raise ServiceError("invalid_settings", "Папка должна быть путём")
        return value.strip()
    if key == "application_ids":
        return _strings(value, "Список приложений")
    if key == "glossary":
        return _glossary(value)
    if key == "hotkey":
        return _hotkey(value)
    raise ServiceError("invalid_settings", f"Неизвестное поле {key}")


def _number(key: str, value, low: float, high: float) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ServiceError("invalid_settings", f"{key} должен быть числом")
    number = float(value)
    if number < low or number > high:
        raise ServiceError("invalid_settings", f"{key} вне диапазона {low}–{high}")
    return number


def _strings(value, label: str) -> list[str]:
    if not isinstance(value, list) or len(value) > 40:
        raise ServiceError("invalid_settings", f"{label} — это список строк")
    result = []
    for item in value:
        if not isinstance(item, str):
            raise ServiceError("invalid_settings", f"{label} — это список строк")
        item = item.strip()
        if not item or len(item) > 200:
            raise ServiceError("invalid_settings", f"{label}: пустой или слишком длинный идентификатор")
        if item not in result:
            result.append(item)
    return result


def _glossary(value) -> list[dict]:
    if not isinstance(value, list) or len(value) > 100:
        raise ServiceError("invalid_settings", "Глоссарий — это список замен")
    result = []
    for item in value:
        if not isinstance(item, dict):
            raise ServiceError("invalid_settings", "Замена — это объект from и to")
        source = item.get("from")
        replacement = item.get("to")
        if not isinstance(source, str) or not isinstance(replacement, str):
            raise ServiceError("invalid_settings", "Замена — это строки from и to")
        source = source.strip()
        if not source or len(source) > 80 or len(replacement) > 80:
            raise ServiceError("invalid_settings", "Текст замены пустой или длиннее 80 символов")
        result.append({"from": source, "to": replacement})
    return result


def _hotkey(value):
    if value is None:
        return None
    if not isinstance(value, dict):
        raise ServiceError("invalid_settings", "Горячая клавиша — это объект или null")
    key_code = value.get("key_code")
    modifiers = value.get("modifiers")
    if isinstance(key_code, bool) or isinstance(modifiers, bool):
        raise ServiceError("invalid_settings", "Код клавиши и модификаторы — целые числа")
    if not isinstance(key_code, int) or not isinstance(modifiers, int):
        raise ServiceError("invalid_settings", "Код клавиши и модификаторы — целые числа")
    if not 0 <= key_code <= 127 or not 0 <= modifiers <= 0xFFFF:
        raise ServiceError("invalid_settings", "Код клавиши или модификаторы вне диапазона")
    return {"key_code": key_code, "modifiers": modifiers}
