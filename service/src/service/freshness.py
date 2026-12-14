"""Свежесть гипотез. Пишется только при serve --debug, GET /debug/freshness отдаёт срез."""

import math
import threading
import time

_BUCKETS = ("0-5", "5-10", "10-15", "15-20", "20-25", "25+")
_EDGES = (5, 10, 15, 20, 25)


def bucket(seconds: float) -> str:
    start = 0
    for edge in _EDGES:
        if seconds < edge:
            return f"{start}-{edge}"
        start = edge
    return "25+"


def _percentile(values: list[float], percent: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    index = math.ceil(percent / 100 * len(ordered)) - 1
    return round(ordered[max(0, index)], 1)


class Freshness:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._mark: tuple[float, str | None, float | None] | None = None
        self.time_s: dict[str, float] = {}
        self.cpu_s: dict[str, float] = {}
        # (phrase_s, compute_ms, staleness_ms)
        self.partials: list[tuple[float, float, float]] = []
        # (duration_s, latency_ms)
        self.finals: list[tuple[float, float]] = []
        self.skipped = 0

    def tick(self, open_s: float | None, now: float, cpu_s: float | None) -> None:
        with self._lock:
            if self._mark is not None:
                previous, previous_bucket, previous_cpu = self._mark
                elapsed = now - previous
                # Дырка больше секунды — это пауза между фразами, её не клеим к возрасту.
                if previous_bucket is not None and 0 < elapsed <= 1:
                    self.time_s[previous_bucket] = self.time_s.get(previous_bucket, 0.0) + elapsed
                    if cpu_s is not None and previous_cpu is not None:
                        self.cpu_s[previous_bucket] = self.cpu_s.get(previous_bucket, 0.0) + max(0.0, cpu_s - previous_cpu)
            name = None if open_s is None else bucket(open_s)
            self._mark = (now, name, cpu_s)

    def skip(self) -> None:
        with self._lock:
            self.skipped += 1

    def partial(self, phrase_s: float, compute_s: float, staleness_s: float) -> None:
        with self._lock:
            self.partials.append((phrase_s, compute_s * 1000, staleness_s * 1000))
            if len(self.partials) > 4000:
                del self.partials[:1000]

    def final(self, duration_s: float, latency_ms: float) -> None:
        with self._lock:
            self.finals.append((duration_s, latency_ms))
            if len(self.finals) > 1000:
                del self.finals[:200]

    def snapshot(self) -> dict:
        with self._lock:
            partials = list(self.partials)
            finals = list(self.finals)
            time_s = dict(self.time_s)
            cpu_s = dict(self.cpu_s)
            skipped = self.skipped
            open_s = None
            if self._mark is not None and self._mark[1] is not None:
                open_s = self._mark[1]
        by_bucket = []
        for name in _BUCKETS:
            rows = [item for item in partials if bucket(item[0]) == name]
            spent = time_s.get(name, 0.0)
            burned = cpu_s.get(name, 0.0)
            computes = [item[1] for item in rows]
            by_bucket.append(
                {
                    "age": name,
                    "hypotheses": len(rows),
                    "seconds": round(spent, 2),
                    "per_s": round(len(rows) / spent, 2) if spent >= 0.5 else None,
                    "compute_ms_p50": _percentile(computes, 50),
                    "cpu_percent": round(burned / spent * 100, 1) if spent >= 0.5 else None,
                }
            )
        staleness = [item[2] for item in partials]
        return {
            "open_age": open_s,
            "skipped": skipped,
            "partials": len(partials),
            "staleness_ms": {"p50": _percentile(staleness, 50), "p95": _percentile(staleness, 95)},
            "buckets": by_bucket,
            "finals": _final_report(finals),
        }


def _final_report(finals: list[tuple[float, float]]) -> dict:
    targets = {}
    for mark in (10, 15, 25):
        near = [latency for duration, latency in finals if abs(duration - mark) <= 1.5]
        targets[str(mark)] = {
            "n": len(near),
            "latency_ms_p50": _percentile(near, 50),
        }
    recent = [{"duration_s": round(duration, 2), "latency_ms": round(latency, 1)} for duration, latency in finals[-12:]]
    return {"near_s": targets, "recent": recent}


def _process_cpu() -> float | None:
    try:
        import psutil

        times = psutil.Process().cpu_times()
    except Exception:
        return None
    return float(times.user) + float(times.system)


_ENABLED = False
_STATE = Freshness()


def enable() -> None:
    global _ENABLED
    _ENABLED = True


def enabled() -> bool:
    return _ENABLED


def tick(open_s: float | None) -> None:
    if _ENABLED:
        _STATE.tick(open_s, time.monotonic(), _process_cpu())


def skip() -> None:
    if _ENABLED:
        _STATE.skip()


def partial(phrase_s: float, compute_s: float, staleness_s: float) -> None:
    if _ENABLED:
        _STATE.partial(phrase_s, compute_s, staleness_s)


def final(duration_s: float, latency_ms: float) -> None:
    if _ENABLED:
        _STATE.final(duration_s, latency_ms)


def snapshot() -> dict:
    body = _STATE.snapshot()
    from service.backends.onnx_asr import ASR_INTRA_OP_THREADS, ASR_SPIN_US
    from service.hypothesis import MIN_STEP_MS, WINDOW_S

    body["params"] = {
        "asr_threads": ASR_INTRA_OP_THREADS,
        "spin_us": ASR_SPIN_US,
        "window_s": WINDOW_S,
        "step_ms": MIN_STEP_MS,
    }
    return body
