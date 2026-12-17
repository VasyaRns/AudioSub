"""Здоровье процесса для /health и процентиль задержки для /stats.

Формулы не общие с freshness, hub и debug: типы и округление разные.
"""

import math
import os
import shutil
import subprocess
from pathlib import Path

_AUDIO_FRESH_S = 2.0


def percentile(values: list[int], percent: float) -> int | None:
    """Nearest rank: индекс ceil(p/100 * n) - 1 в отсортированном списке."""

    if not values:
        return None
    ordered = sorted(values)
    index = math.ceil(percent / 100 * len(ordered)) - 1
    return ordered[max(0, index)]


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
