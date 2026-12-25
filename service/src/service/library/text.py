"""Разбор файла сессии: дата, строки фразы, SRT и токены поиска."""

import re
from datetime import date, datetime, timedelta

from service.errors import ServiceError

# Слово — буквы и цифры, как unicode61 в FTS5. Префикс «приложе» попадает в «приложение».
_WORD = re.compile(r"[^\W_]+", re.UNICODE)


def parse_day(value: str) -> date:
    if len(value) != 10 or value[4] != "-" or value[7] != "-":
        raise ServiceError("invalid_date", f"Дата должна быть в виде ГГГГ-ММ-ДД: {value}")
    try:
        return date.fromisoformat(value)
    except ValueError:
        raise ServiceError("invalid_date", f"Дата должна быть в виде ГГГГ-ММ-ДД: {value}") from None


_SESSION_SUFFIXES = (".md", ".txt", ".srt")


def session_start(file_name: str) -> datetime | None:
    """Имя `YYYY-MM-DD_HH-mm` и расширение md, txt или srt. Чужие файлы — None."""

    suffix = next((item for item in _SESSION_SUFFIXES if file_name.endswith(item)), None)
    if suffix is None:
        return None
    parts = file_name[: -len(suffix)].split("_")
    if len(parts) != 2 or len(parts[0]) != 10 or len(parts[1]) != 5:
        return None
    date_bits = parts[0].split("-")
    time_bits = parts[1].split("-")
    if len(date_bits) != 3 or len(time_bits) != 2:
        return None
    try:
        year, month, day = (int(bit) for bit in date_bits)
        hour, minute = (int(bit) for bit in time_bits)
        started = datetime(year, month, day, hour, minute)
    except ValueError:
        return None
    return started


def split_source(body: str) -> tuple[str, str]:
    if body.startswith("{mic} "):
        return "mic", body[6:]
    if body == "{mic}":
        return "mic", ""
    return "sys", body


def phrase_records(text: str, started: datetime) -> list[tuple[datetime, str, str]]:
    """Строки `[HH:MM:SS] текст` вместе с каналом. `{mic}` снимается с текста."""

    day = started.replace(hour=0, minute=0, second=0, microsecond=0)
    previous = started - timedelta(seconds=60)
    result: list[tuple[datetime, str, str]] = []
    for raw in text.splitlines():
        parsed = _parse_phrase_record(raw)
        if parsed is None:
            continue
        seconds, body, source = parsed
        moment = day + timedelta(seconds=seconds)
        while (previous - moment).total_seconds() > 12 * 3600:
            day += timedelta(days=1)
            moment = day + timedelta(seconds=seconds)
        previous = max(previous, moment)
        result.append((moment, body, source))
    return result


def phrase_lines(text: str, started: datetime) -> list[tuple[datetime, str]]:
    """Строки `[HH:MM:SS] текст`. Откат больше 12 часов — следующие сутки."""

    return [(moment, body) for moment, body, _source in phrase_records(text, started)]


_STAMP = re.compile(r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$")
_SRT_TIME = re.compile(
    r"(\d{2}):(\d{2}):(\d{2}),(\d{3})\s+-->\s+(\d{2}):(\d{2}):(\d{2}),(\d{3})"
)


def _session_name(text: str, session_id: str) -> str:
    lines = text.splitlines()
    first = lines[0].strip() if lines else ""
    if first.startswith("#"):
        name = first[1:].strip()
        if name:
            return name
    if _STAMP.match(first):
        return first
    return session_id


def _header(suffix: str, moment: datetime) -> str:
    stamp = moment.strftime("%Y-%m-%d %H:%M")
    if suffix == ".md":
        return f"# {stamp}\n"
    if suffix == ".txt":
        return f"{stamp}\n"
    return ""


def _srt_stamp(seconds: float) -> str:
    total = max(0, int(round(seconds * 1000)))
    hours, rest = divmod(total, 3_600_000)
    minutes, rest = divmod(rest, 60_000)
    secs, millis = divmod(rest, 1000)
    return f"{hours:02d}:{minutes:02d}:{secs:02d},{millis:03d}"


def _srt_block(n: int, start_s: float, end_s: float, body: str) -> str:
    return f"{n}\n{_srt_stamp(start_s)} --> {_srt_stamp(end_s)}\n{body}\n\n"


def srt_records(text: str, started: datetime) -> list[tuple[datetime, datetime, str, str]]:
    result: list[tuple[datetime, datetime, str, str]] = []
    for block in re.split(r"\n\s*\n", text.strip()):
        lines = [line.strip("\ufeff").strip() for line in block.splitlines() if line.strip()]
        if not lines:
            continue
        time_at = 1 if lines[0].isdigit() else 0
        if time_at >= len(lines):
            continue
        match = _SRT_TIME.fullmatch(lines[time_at])
        if match is None:
            continue
        start = started + _srt_offset(match, 1)
        end = started + _srt_offset(match, 5)
        body = " ".join(lines[time_at + 1 :]).strip()
        source, body = split_source(body)
        if body:
            result.append((start, end, body, source))
    return result


def srt_cues(text: str, started: datetime) -> list[tuple[datetime, datetime, str]]:
    return [(start, end, body) for start, end, body, _source in srt_records(text, started)]


def _srt_offset(match: re.Match[str], group: int) -> timedelta:
    hours, minutes, seconds, millis = (int(match.group(group + offset)) for offset in range(4))
    return timedelta(hours=hours, minutes=minutes, seconds=seconds, milliseconds=millis)


def _fts_query(tokens: list[str]) -> str:
    # Звезда снаружи кавычек — префикс токена. Сырой текст пользователя в MATCH не подставляется.
    return " AND ".join('"' + token.replace('"', '""') + '"*' for token in tokens)


def _parse_phrase(line: str) -> tuple[int, str] | None:
    if len(line) < 11:
        return None
    prefix = line[:11]
    if prefix[0] != "[" or prefix[3] != ":" or prefix[6] != ":" or prefix[9] != "]" or prefix[10] != " ":
        return None

    def number(at: int) -> int | None:
        pair = prefix[at : at + 2]
        if not pair.isdigit():
            return None
        return int(pair)

    hours, minutes, seconds = number(1), number(4), number(7)
    if hours is None or minutes is None or seconds is None:
        return None
    if hours >= 24 or minutes >= 60 or seconds >= 60:
        return None
    body = line[11:].strip()
    if not body:
        return None
    _source, body = split_source(body)
    if not body:
        return None
    return hours * 3600 + minutes * 60 + seconds, body


def _parse_phrase_record(line: str) -> tuple[int, str, str] | None:
    parsed = _parse_phrase(line)
    if parsed is None:
        return None
    seconds, body = parsed
    raw = line[11:].strip()
    source, _text = split_source(raw)
    return seconds, body, source


def _word_count(text: str) -> int:
    return sum(1 for part in text.split() if any(char.isalpha() or char.isnumeric() for char in part))


def _day_start(day: date) -> str:
    return datetime(day.year, day.month, day.day).isoformat(timespec="seconds")
