"""SQLite-кэш расшифровок. Источник правды — файл сессии, базу можно удалить."""

import array
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import threading
import time

import psutil
from datetime import date, datetime, timedelta
from importlib.metadata import PackageNotFoundError, version
from pathlib import Path

from service.errors import ServiceError

# Слово — буквы и цифры, как unicode61 в FTS5. Префикс «приложе» попадает в «приложение».
_WORD = re.compile(r"[^\W_]+", re.UNICODE)
_AUDIO_FRESH_S = 2.0

_SCHEMA = """
CREATE TABLE IF NOT EXISTS sessions (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    started_at TEXT NOT NULL,
    ended_at TEXT,
    duration_s INTEGER NOT NULL,
    phrases INTEGER NOT NULL,
    words INTEGER NOT NULL,
    model_id TEXT
);
CREATE TABLE IF NOT EXISTS files (
    path TEXT PRIMARY KEY,
    session_id TEXT NOT NULL,
    mtime_ns INTEGER NOT NULL,
    size INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS phrases (
    session_id TEXT NOT NULL,
    n INTEGER NOT NULL,
    start_ms INTEGER NOT NULL,
    end_ms INTEGER NOT NULL,
    ts TEXT NOT NULL,
    text TEXT NOT NULL,
    latency_ms INTEGER,
    PRIMARY KEY (session_id, n)
);
CREATE VIRTUAL TABLE IF NOT EXISTS phrases_fts USING fts5(
    text,
    content='phrases',
    content_rowid='rowid',
    tokenize="unicode61 remove_diacritics 2"
);
CREATE TRIGGER IF NOT EXISTS phrases_ai AFTER INSERT ON phrases BEGIN
    INSERT INTO phrases_fts(rowid, text) VALUES (new.rowid, new.text);
END;
CREATE TRIGGER IF NOT EXISTS phrases_ad AFTER DELETE ON phrases BEGIN
    INSERT INTO phrases_fts(phrases_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
END;
CREATE TRIGGER IF NOT EXISTS phrases_au AFTER UPDATE ON phrases BEGIN
    INSERT INTO phrases_fts(phrases_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
    INSERT INTO phrases_fts(rowid, text) VALUES (new.rowid, new.text);
END;
"""


def folder_path() -> Path:
    override = os.environ.get("AUDIOSUB_SUBTITLES")
    if override:
        return Path(override).expanduser()
    return Path.home() / "Documents" / "Subtitles"


def database_path() -> Path:
    override = os.environ.get("AUDIOSUB_INDEX")
    if override:
        return Path(override).expanduser()
    return Path.home() / "Library" / "Application Support" / "Subtitles" / "index.db"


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


def phrase_lines(text: str, started: datetime) -> list[tuple[datetime, str]]:
    """Строки `[HH:MM:SS] текст`. Откат больше 12 часов — следующие сутки."""

    day = started.replace(hour=0, minute=0, second=0, microsecond=0)
    previous = started - timedelta(seconds=60)
    result: list[tuple[datetime, str]] = []
    for raw in text.splitlines():
        parsed = _parse_phrase(raw)
        if parsed is None:
            continue
        seconds, body = parsed
        moment = day + timedelta(seconds=seconds)
        while (previous - moment).total_seconds() > 12 * 3600:
            day += timedelta(days=1)
            moment = day + timedelta(seconds=seconds)
        previous = max(previous, moment)
        result.append((moment, body))
    return result


def percentile(values: list[int], percent: float) -> int | None:
    """Nearest rank: индекс ceil(p/100 * n) - 1 в отсортированном списке."""

    if not values:
        return None
    ordered = sorted(values)
    index = math.ceil(percent / 100 * len(ordered)) - 1
    return ordered[max(0, index)]


class Journal:
    """Запись живой сессии и сверка папки с базой."""

    def __init__(self, folder: Path, database: Path, model_id: str | None) -> None:
        self.folder = folder.expanduser()
        self.database = database.expanduser()
        self.model_id = model_id
        self.level_db: float | None = None
        self.last_audio = 0.0
        self._lock = threading.Lock()
        self._active: dict[str, int] = {}
        self._deferred: dict[str, tuple[datetime, str]] = {}
        self._paths: dict[str, Path] = {}
        self._settings = None
        self._next_folder: Path | None = None
        # (monotonic, user+system). Окно около 5 с — то же, что process_cpu_percent у /debug/threads.
        self._cpu_marks: list[tuple[float, float]] = []

    def bind(self, settings) -> None:
        """Настройки нужны автоудалению. Папка из них применяется в `adopt`."""

        self._settings = settings

    def adopt(self, document: dict) -> None:
        """Новая папка. Пока сессия пишется, смена ждёт её конца. `AUDIOSUB_SUBTITLES` сильнее файла."""

        if os.environ.get("AUDIOSUB_SUBTITLES"):
            return
        raw = str(document.get("folder") or "").strip()
        folder = Path(raw).expanduser() if raw else Path.home() / "Documents" / "Subtitles"

        def run(_connection: sqlite3.Connection) -> None:
            if self._active or self._deferred:
                self._next_folder = folder
                return
            self.folder = folder
            self._next_folder = None

        self._with(run)

    def open(self) -> None:
        self._with(self._sync)

    def note_audio(self, pcm: bytes) -> None:
        count = len(pcm) // 2
        if count == 0:
            return
        samples = array.array("h")
        samples.frombytes(pcm[: count * 2])
        if sys.byteorder != "little":
            samples.byteswap()
        total = 0
        for sample in samples:
            total += sample * sample
        rms = (total / count) ** 0.5 / 32768
        db = -96.0 if rms <= 1e-8 else 20 * math.log10(rms)
        self.level_db = round(db, 1)
        self.last_audio = time.monotonic()

    def begin_session(
        self,
        started: datetime | None = None,
        *,
        defer: bool = False,
        file_format: str = "md",
    ) -> str:
        """`defer` — не создавать файл, пока нет первой фразы. Так тишина не оставляет пустую сессию."""

        moment = (started or datetime.now()).replace(second=0, microsecond=0)
        session_id = moment.strftime("%Y-%m-%d_%H-%M")
        chosen = file_format if file_format in ("md", "txt", "srt") else "md"

        def run(connection: sqlite3.Connection) -> str:
            if defer:
                self._deferred[session_id] = (moment, chosen)
                return session_id
            self._materialize(connection, session_id, moment, chosen)
            return session_id

        return self._with(run)

    def _materialize(
        self,
        connection: sqlite3.Connection,
        session_id: str,
        moment: datetime,
        file_format: str,
    ) -> None:
        suffix = {"md": ".md", "txt": ".txt", "srt": ".srt"}.get(file_format, ".md")
        self.folder.mkdir(parents=True, exist_ok=True)
        path = self._existing_path(session_id) or (self.folder / f"{session_id}{suffix}").absolute()
        self._paths[session_id] = path
        if not path.exists() or path.stat().st_size == 0:
            if not path.exists():
                path.touch()
            header = _header(path.suffix, moment)
            if header and path.stat().st_size == 0:
                _append_text(path, header)
        self._sync_one(connection, path)
        if self.model_id:
            connection.execute(
                "UPDATE sessions SET model_id = ? WHERE id = ? AND model_id IS NULL",
                (self.model_id, session_id),
            )
        self._active[session_id] = self._active.get(session_id, 0) + 1

    def append_phrase(
        self,
        session_id: str,
        start_s: float,
        end_s: float,
        text: str,
        latency_ms: int,
    ) -> None:
        body = " ".join(text.split())
        if not body:
            return

        def run(connection: sqlite3.Connection) -> None:
            deferred = self._deferred.pop(session_id, None)
            if deferred is not None:
                self._materialize(connection, session_id, deferred[0], deferred[1])
            row = connection.execute(
                "SELECT started_at, phrases, words FROM sessions WHERE id = ?",
                (session_id,),
            ).fetchone()
            if row is None:
                raise ServiceError("not_found", "Нет такой сессии")
            started = datetime.fromisoformat(row[0])
            shown = (started + timedelta(seconds=start_s)).replace(microsecond=0)
            path = self._path(session_id)
            n = int(row[1]) + 1
            if path.suffix == ".srt":
                _append_text(path, _srt_block(n, start_s, end_s, body))
            else:
                _append_text(path, f"[{shown.strftime('%H:%M:%S')}] {body}\n")
            connection.execute(
                """
                INSERT INTO phrases(session_id, n, start_ms, end_ms, ts, text, latency_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    session_id,
                    n,
                    int(round(start_s * 1000)),
                    int(round(end_s * 1000)),
                    shown.isoformat(timespec="seconds"),
                    body,
                    int(latency_ms),
                ),
            )
            now = datetime.now().replace(microsecond=0)
            connection.execute(
                """
                UPDATE sessions
                SET phrases = ?, words = ?, ended_at = ?, duration_s = ?
                WHERE id = ?
                """,
                (
                    n,
                    int(row[2]) + _word_count(body),
                    now.isoformat(timespec="seconds"),
                    max(0, int((now - started).total_seconds())),
                    session_id,
                ),
            )
            _remember(connection, path, session_id)

        self._with(run)

    def end_session(self, session_id: str) -> None:
        def run(connection: sqlite3.Connection) -> None:
            if session_id in self._deferred:
                self._deferred.pop(session_id, None)
                self._take_next_folder()
                return
            left = self._active.get(session_id, 0) - 1
            if left > 0:
                self._active[session_id] = left
                return
            self._active.pop(session_id, None)
            self._paths.pop(session_id, None)
            self._take_next_folder()
            row = connection.execute(
                "SELECT started_at FROM sessions WHERE id = ?",
                (session_id,),
            ).fetchone()
            if row is None:
                return
            started = datetime.fromisoformat(row[0])
            now = datetime.now().replace(microsecond=0)
            connection.execute(
                "UPDATE sessions SET ended_at = ?, duration_s = ? WHERE id = ?",
                (
                    now.isoformat(timespec="seconds"),
                    max(0, int((now - started).total_seconds())),
                    session_id,
                ),
            )

        self._with(run)

    def sessions(self, since: date | None = None, until: date | None = None) -> list[dict]:
        if since is not None and until is not None and since > until:
            raise ServiceError("invalid_date", "Начало периода позже конца")

        def run(connection: sqlite3.Connection) -> list[dict]:
            self._sync(connection)
            rows = connection.execute(
                """
                SELECT id, name, started_at, duration_s, phrases, words, model_id
                FROM sessions
                ORDER BY started_at DESC
                """
            ).fetchall()
            result = []
            for row in rows:
                day = row[2][:10]
                if since is not None and day < since.isoformat():
                    continue
                if until is not None and day > until.isoformat():
                    continue
                result.append(_session_dict(row, self._writing(row[0])))
            return result

        return self._with(run)

    def session(self, session_id: str) -> dict:
        _require_id(session_id)

        def run(connection: sqlite3.Connection) -> dict:
            self._sync(connection)
            row = connection.execute(
                """
                SELECT id, name, started_at, duration_s, phrases, words, model_id
                FROM sessions WHERE id = ?
                """,
                (session_id,),
            ).fetchone()
            if row is None:
                raise ServiceError("not_found", "Нет такой сессии")
            phrases = [
                {
                    "n": item[0],
                    "ts": item[1],
                    "start_ms": item[2],
                    "end_ms": item[3],
                    "text": item[4],
                }
                for item in connection.execute(
                    """
                    SELECT n, ts, start_ms, end_ms, text
                    FROM phrases WHERE session_id = ? ORDER BY n
                    """,
                    (session_id,),
                )
            ]
            return {"session": _session_dict(row, self._writing(session_id)), "phrases": phrases}

        return self._with(run)

    def raw_media_type(self, session_id: str) -> str:
        suffix = self._path(session_id).suffix
        if suffix == ".txt":
            return "text/plain; charset=utf-8"
        if suffix == ".srt":
            return "application/x-subrip; charset=utf-8"
        return "text/markdown; charset=utf-8"

    def raw(self, session_id: str) -> bytes:
        _require_id(session_id)
        path = self._path(session_id)
        if not path.is_file():
            raise ServiceError("not_found", "Нет такой сессии")
        try:
            return path.read_bytes()
        except OSError as error:
            raise ServiceError("library_unreadable", f"Не удалось прочитать {path}: {error}") from error

    def search(self, query: str) -> list[dict]:
        stripped = query.strip()
        if not stripped:
            raise ServiceError("query_empty", "Пустой запрос")
        tokens = _WORD.findall(stripped)

        def run(connection: sqlite3.Connection) -> list[dict]:
            self._sync(connection)
            if not tokens:
                return []
            try:
                rows = connection.execute(
                    """
                    SELECT p.session_id, p.n
                    FROM phrases_fts
                    JOIN phrases p ON p.rowid = phrases_fts.rowid
                    JOIN sessions s ON s.id = p.session_id
                    WHERE phrases_fts MATCH ?
                    ORDER BY s.started_at DESC, p.n ASC
                    """,
                    (_fts_query(tokens),),
                ).fetchall()
            except sqlite3.OperationalError as error:
                raise ServiceError("index_failed", f"Не удалось выполнить поиск: {error}") from error
            grouped: dict[str, list[int]] = {}
            for session_id, n in rows:
                bucket = grouped.setdefault(session_id, [])
                number = int(n)
                if number not in bucket:
                    bucket.append(number)
            return [{"session_id": session_id, "phrase_ns": numbers} for session_id, numbers in grouped.items()]

        return self._with(run)

    def stats(self, days: int, today: date | None = None) -> dict:
        if not 1 <= days <= 366:
            raise ServiceError("invalid_days", "days должен быть от 1 до 366")
        today = today or date.today()
        series_start = today - timedelta(days=days - 1)
        # Карточке «ко вчера» нужен предыдущий день, даже если ряд — только сегодня.
        fetch_start = min(series_start, today - timedelta(days=1))
        fetch_end = today + timedelta(days=1)

        def run(connection: sqlite3.Connection) -> dict:
            self._sync(connection)
            rows = connection.execute(
                """
                SELECT started_at, duration_s, phrases, words
                FROM sessions
                WHERE started_at >= ? AND started_at < ?
                """,
                (_day_start(fetch_start), _day_start(fetch_end)),
            ).fetchall()
            by_day: dict[str, list[tuple[int, int, int]]] = {}
            for started_at, duration_s, phrases, words in rows:
                by_day.setdefault(started_at[:10], []).append((int(duration_s), int(phrases), int(words)))

            def bucket(day: date) -> dict:
                items = by_day.get(day.isoformat(), [])
                return {
                    "duration_s": sum(item[0] for item in items),
                    "phrases": sum(item[1] for item in items),
                    "words": sum(item[2] for item in items),
                    "sessions": len(items),
                }

            series = []
            for offset in range(days - 1, -1, -1):
                day = today - timedelta(days=offset)
                item = bucket(day)
                item["date"] = day.isoformat()
                series.append(item)
            latencies = [
                int(row[0])
                for row in connection.execute(
                    """
                    SELECT phrases.latency_ms
                    FROM phrases
                    JOIN sessions ON sessions.id = phrases.session_id
                    WHERE phrases.latency_ms IS NOT NULL
                      AND sessions.started_at >= ? AND sessions.started_at < ?
                    """,
                    (_day_start(series_start), _day_start(fetch_end)),
                )
            ]
            return {
                "today": bucket(today),
                "yesterday": bucket(today - timedelta(days=1)),
                "days": series,
                "latency_ms": {"p50": percentile(latencies, 50), "p95": percentile(latencies, 95)},
            }

        return self._with(run)

    def _service_cpu(self) -> float | None:
        try:
            times = psutil.Process().cpu_times()
        except psutil.Error:
            return None
        return service_cpu_percent(self._cpu_marks, time.monotonic(), float(times.user) + float(times.system))

    def health(self) -> dict:
        fresh = self.last_audio > 0 and (time.monotonic() - self.last_audio) <= _AUDIO_FRESH_S
        cpu, memory = _usage()
        window = self._service_cpu()
        if window is not None:
            cpu = window
        from service.build_id import BUILD

        try:
            service_version = version("service")
        except PackageNotFoundError:
            service_version = "0.1.0"
        return {
            "permission": None,
            "audio": fresh,
            "level_db": self.level_db if fresh else None,
            "model_loaded": True,
            "model_id": self.model_id,
            "disk_free_bytes": _disk_free(self.folder),
            "version": service_version,
            "build": BUILD,
            "cpu_percent": cpu,
            "memory_bytes": memory,
        }

    def _take_next_folder(self) -> None:
        if self._active or self._deferred or self._next_folder is None:
            return
        self.folder = self._next_folder
        self._next_folder = None

    def _writing(self, session_id: str) -> bool:
        # Отложенная запись той же минуты допишет в уже лежащий файл: трогать его так же нельзя.
        return session_id in self._active or session_id in self._deferred

    def _existing_path(self, session_id: str) -> Path | None:
        known = self._paths.get(session_id)
        if known is not None and known.is_file():
            return known
        for suffix in _SESSION_SUFFIXES:
            candidate = (self.folder / f"{session_id}{suffix}").absolute()
            if candidate.is_file():
                return candidate
        return None

    def _path(self, session_id: str) -> Path:
        return self._existing_path(session_id) or (self.folder / f"{session_id}.md").absolute()

    def _purge_files(self) -> None:
        if self._settings is None:
            return
        days = self._settings.load()["retention_days"]
        if not isinstance(days, int) or days < 1 or not self.folder.is_dir():
            return
        cutoff = datetime.now().date() - timedelta(days=days)
        try:
            entries = list(self.folder.iterdir())
        except OSError:
            return
        for entry in entries:
            started = session_start(entry.name)
            if started is None or not entry.is_file() or started.date() >= cutoff:
                continue
            if entry.stem in self._active or entry.stem in self._deferred:
                continue
            try:
                entry.unlink()
            except OSError:
                continue

    def _with(self, run):
        with self._lock:
            self.database.parent.mkdir(parents=True, exist_ok=True)
            connection = sqlite3.connect(self.database)
            try:
                connection.execute("PRAGMA journal_mode=WAL")
                _ensure(connection)
                result = run(connection)
                connection.commit()
                return result
            except ServiceError:
                connection.rollback()
                raise
            except sqlite3.Error as error:
                connection.rollback()
                raise ServiceError("index_failed", f"Не удалось обновить индекс: {error}") from error
            finally:
                connection.close()

    def _sync(self, connection: sqlite3.Connection) -> None:
        if not self.folder.exists():
            _delete_all(connection)
            return
        if not self.folder.is_dir():
            raise ServiceError("library_unreadable", f"Папка расшифровок не каталог: {self.folder}")
        self._purge_files()
        try:
            entries = list(self.folder.iterdir())
        except OSError as error:
            raise ServiceError("library_unreadable", f"Не удалось прочитать {self.folder}: {error}") from error
        seen: set[str] = set()
        order = {".md": 0, ".txt": 1, ".srt": 2}
        for entry in sorted(entries, key=lambda item: order.get(item.suffix, 9)):
            if entry.name.startswith(".") or not entry.is_file():
                continue
            if session_start(entry.name) is None or entry.stem in seen:
                continue
            seen.add(entry.stem)
            self._sync_one(connection, entry.absolute())
        stale = [
            row[0]
            for row in connection.execute("SELECT id FROM sessions")
            if row[0] not in seen
        ]
        for session_id in stale:
            _delete_session(connection, session_id)
            self._active.pop(session_id, None)

    def _sync_one(self, connection: sqlite3.Connection, path: Path) -> None:
        session_id = path.stem
        try:
            stat = path.stat()
        except OSError as error:
            raise ServiceError("library_unreadable", f"Не удалось прочитать {path}: {error}") from error
        current = connection.execute(
            "SELECT size, mtime_ns FROM files WHERE path = ?",
            (str(path),),
        ).fetchone()
        if current is not None and current[0] == stat.st_size and current[1] == stat.st_mtime_ns:
            return
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeError:
            return
        except OSError as error:
            raise ServiceError("library_unreadable", f"Не удалось прочитать {path}: {error}") from error
        started = session_start(path.name)
        if started is None:
            return
        if path.suffix == ".srt":
            parsed = srt_cues(text, started)
        else:
            parsed = [(moment, moment, body) for moment, body in phrase_lines(text, started)]
        connection.execute("DELETE FROM phrases WHERE session_id = ?", (session_id,))
        connection.executemany(
            """
            INSERT INTO phrases(session_id, n, start_ms, end_ms, ts, text, latency_ms)
            VALUES (?, ?, ?, ?, ?, ?, NULL)
            """,
            (
                (
                    session_id,
                    n,
                    int((start - started).total_seconds() * 1000),
                    int((end - started).total_seconds() * 1000),
                    start.isoformat(timespec="seconds"),
                    body,
                )
                for n, (start, end, body) in enumerate(parsed, start=1)
            ),
        )
        if parsed:
            ended = parsed[-1][1]
            duration = max(0, int((ended - started).total_seconds()))
            ended_at = ended.isoformat(timespec="seconds")
        else:
            duration = 0
            ended_at = None
        connection.execute(
            """
            INSERT INTO sessions(id, name, started_at, ended_at, duration_s, phrases, words, model_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, NULL)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                started_at = excluded.started_at,
                ended_at = excluded.ended_at,
                duration_s = excluded.duration_s,
                phrases = excluded.phrases,
                words = excluded.words
            """,
            (
                session_id,
                _session_name(text, session_id),
                started.isoformat(timespec="seconds"),
                ended_at,
                duration,
                len(parsed),
                sum(_word_count(body) for _, _, body in parsed),
            ),
        )
        _remember(connection, path, session_id)


def _ensure(connection: sqlite3.Connection) -> None:
    try:
        connection.executescript(_SCHEMA)
    except sqlite3.OperationalError as error:
        raise ServiceError("fts_unavailable", "В этой сборке SQLite нет FTS5") from error


def _remember(connection: sqlite3.Connection, path: Path, session_id: str) -> None:
    stat = path.stat()
    connection.execute(
        """
        INSERT INTO files(path, session_id, mtime_ns, size)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(path) DO UPDATE SET
            session_id = excluded.session_id,
            mtime_ns = excluded.mtime_ns,
            size = excluded.size
        """,
        (str(path), session_id, stat.st_mtime_ns, stat.st_size),
    )


def _delete_session(connection: sqlite3.Connection, session_id: str) -> None:
    connection.execute("DELETE FROM phrases WHERE session_id = ?", (session_id,))
    connection.execute("DELETE FROM files WHERE session_id = ?", (session_id,))
    connection.execute("DELETE FROM sessions WHERE id = ?", (session_id,))


def _delete_all(connection: sqlite3.Connection) -> None:
    connection.execute("DELETE FROM phrases")
    connection.execute("DELETE FROM files")
    connection.execute("DELETE FROM sessions")


def _session_dict(row: tuple, active: bool) -> dict:
    return {
        "id": row[0],
        "name": row[1],
        "started_at": row[2],
        "duration_s": int(row[3]),
        "phrases": int(row[4]),
        "words": int(row[5]),
        "model_id": row[6],
        "active": active,
    }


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


def srt_cues(text: str, started: datetime) -> list[tuple[datetime, datetime, str]]:
    result: list[tuple[datetime, datetime, str]] = []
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
        if body:
            result.append((start, end, body))
    return result


def _srt_offset(match: re.Match[str], group: int) -> timedelta:
    hours, minutes, seconds, millis = (int(match.group(group + offset)) for offset in range(4))
    return timedelta(hours=hours, minutes=minutes, seconds=seconds, milliseconds=millis)


def _require_id(session_id: str) -> None:
    if session_start(f"{session_id}.md") is None:
        raise ServiceError("not_found", "Нет такой сессии")


def _append_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("ab") as handle:
        handle.write(text.encode("utf-8"))
        handle.flush()
        os.fsync(handle.fileno())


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
    return hours * 3600 + minutes * 60 + seconds, body


def _word_count(text: str) -> int:
    return sum(1 for part in text.split() if any(char.isalpha() or char.isnumeric() for char in part))


def _day_start(day: date) -> str:
    return datetime(day.year, day.month, day.day).isoformat(timespec="seconds")


def _disk_free(folder: Path) -> int:
    candidate = folder if folder.exists() else folder.parent
    if not candidate.exists():
        candidate = Path.home()
    try:
        return shutil.disk_usage(candidate).free
    except OSError:
        return shutil.disk_usage(Path.home()).free


def service_cpu_percent(marks: list[tuple[float, float]], now: float, cpu_s: float) -> float | None:
    """Доля одного ядра по user+system. Окно около 5 с, иначе — с прошлого среза.

    `ps %cpu` — затухающее среднее ядра и с Activity Monitor не сходится.
    Та же формула, что `process_cpu_percent` у GET /debug/threads.
    """

    marks.append((now, cpu_s))
    while len(marks) > 1 and now - marks[0][0] > 6.5:
        del marks[0]
    baseline = None
    for mark in marks[:-1]:
        if now - mark[0] >= 4.5:
            baseline = mark
            break
    if baseline is None and len(marks) >= 2 and now - marks[0][0] >= 0.4:
        baseline = marks[0]
    if baseline is None:
        return None
    elapsed = now - baseline[0]
    if elapsed < 0.4:
        return None
    return round(max(0.0, cpu_s - baseline[1]) / elapsed * 100, 1)


def _usage() -> tuple[float | None, int | None]:
    try:
        env = os.environ.copy()
        env["LC_ALL"] = "C"
        out = subprocess.check_output(
            ["ps", "-o", "%cpu=,rss=", "-p", str(os.getpid())],
            text=True,
            timeout=1,
            env=env,
        )
        cpu_text, rss_text = out.split()
        return float(cpu_text), int(rss_text) * 1024
    except (OSError, ValueError, subprocess.SubprocessError):
        return None, None
