"""Срез CPU потоков для GET /debug/threads.

Времена user и system берёт psutil.Process().threads(). На macOS psutil 7.2.2
кладёт в id не системный номер потока, а позицию 1…N в task_threads. За 5 секунд
порядок может сдвинуться, и прирост припишется чужому потоку. Поэтому позицию
сразу сопоставляем с id ядра и именем из того же списка.
"""

import asyncio
import ctypes
import threading
import time
from ctypes import POINTER, Structure, byref, c_char, c_int, c_uint, c_uint32, c_uint64, c_void_p, sizeof

import psutil

from service.errors import ServiceError
from service.vad import trace_snapshot

INTERVAL_S = 5.0

_THREAD_IDENTIFIER_INFO = 4
_THREAD_EXTENDED_INFO = 5


class _IdentifierInfo(Structure):
    _fields_ = [
        ("thread_id", c_uint64),
        ("thread_handle", c_uint64),
        ("dispatch_qaddr", c_uint64),
    ]


class _ExtendedInfo(Structure):
    _fields_ = [
        ("pth_user_time", c_uint64),
        ("pth_system_time", c_uint64),
        ("pth_cpu_usage", c_int),
        ("pth_policy", c_int),
        ("pth_run_state", c_int),
        ("pth_flags", c_int),
        ("pth_sleep_time", c_int),
        ("pth_curpri", c_int),
        ("pth_priority", c_int),
        ("pth_maxpriority", c_int),
        ("pth_name", c_char * 64),
    ]


_libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
_libc.mach_task_self.restype = c_uint
_libc.task_threads.argtypes = [c_uint, POINTER(POINTER(c_uint)), POINTER(c_uint32)]
_libc.task_threads.restype = c_int
_libc.thread_info.argtypes = [c_uint, c_int, c_void_p, POINTER(c_uint32)]
_libc.thread_info.restype = c_int
_libc.vm_deallocate.argtypes = [c_uint, c_uint64, c_uint64]
_libc.vm_deallocate.restype = c_int
_libc.mach_port_deallocate.argtypes = [c_uint, c_uint]
_libc.mach_port_deallocate.restype = c_int

# tid -> (user_s, system_s, name)
Snapshot = dict[int, tuple[float, float, str | None]]


def diff_threads(before: Snapshot, after: Snapshot, interval_s: float) -> dict:
    """Приращение user+system по потокам, которые живы в конце окна."""

    raw = []
    for tid, (user_s, system_s, name) in after.items():
        previous_user, previous_system, _previous_name = before.get(tid, (0.0, 0.0, None))
        user_delta = max(0.0, user_s - previous_user)
        system_delta = max(0.0, system_s - previous_system)
        raw.append((user_delta + system_delta, user_delta, system_delta, tid, name))
    raw.sort(key=lambda item: (-item[0], item[3]))
    items = [
        {
            "id": tid,
            "name": name,
            "cpu_s": round(cpu_s, 4),
            "user_s": round(user_delta, 4),
            "system_s": round(system_delta, 4),
            "cpu_percent": _percent(cpu_s, interval_s),
        }
        for cpu_s, user_delta, system_delta, tid, name in raw
    ]
    total = sum(item[0] for item in raw)
    return {
        "interval_s": interval_s,
        "threads": len(items),
        "cpu_s": round(total, 4),
        "cpu_percent": _percent(total, interval_s),
        "items": items,
    }


async def sample_threads(interval_s: float = INTERVAL_S) -> dict:
    """Два среза с паузой. Пауза через asyncio, чтобы цикл успевал кормить VAD."""

    if interval_s < 0:
        raise ServiceError("debug_unavailable", "Окно замера не может быть отрицательным")
    before = _snapshot()
    vad_before = trace_snapshot()
    process_before = _process_cpu()
    started = time.perf_counter()
    await asyncio.sleep(interval_s)
    elapsed = time.perf_counter() - started
    after = _snapshot()
    vad_after = trace_snapshot()
    report = diff_threads(before, after, elapsed)
    report["interval_s"] = round(elapsed, 3)
    process_cpu = max(0.0, _process_cpu() - process_before)
    report["process_cpu_s"] = round(process_cpu, 4)
    report["process_cpu_percent"] = _percent(process_cpu, elapsed)
    report["vad"] = _vad_delta(vad_before, vad_after, elapsed)
    return report


def _snapshot() -> Snapshot:
    mismatch: tuple[int, int] | None = None
    for _ in range(3):
        try:
            ps_threads = psutil.Process().threads()
        except psutil.Error as error:
            raise ServiceError("debug_unavailable", f"psutil не отдал потоки: {error}") from error
        mach = _mach_threads()
        if len(ps_threads) != len(mach):
            mismatch = (len(ps_threads), len(mach))
            continue
        names = {thread.native_id: thread.name for thread in threading.enumerate() if thread.native_id}
        found: Snapshot = {}
        for index, item in enumerate(ps_threads):
            tid, kernel = mach[index]
            if tid in found:
                raise ServiceError("debug_unavailable", f"Повторный id потока {tid}")
            found[tid] = (float(item.user_time), float(item.system_time), _label(names.get(tid), kernel))
        return found
    assert mismatch is not None
    raise ServiceError(
        "debug_unavailable",
        f"psutil видит {mismatch[0]} потоков, ядро {mismatch[1]}: срез разошёлся",
    )


def _mach_threads() -> list[tuple[int, str | None]]:
    task = _libc.mach_task_self()
    array = POINTER(c_uint)()
    count = c_uint32()
    status = _libc.task_threads(task, byref(array), byref(count))
    if status != 0:
        raise ServiceError("debug_unavailable", f"task_threads вернул {status}")
    rows: list[tuple[int, str | None]] = []
    try:
        for index in range(count.value):
            port = array[index]
            try:
                rows.append(_describe(port))
            finally:
                _libc.mach_port_deallocate(task, port)
    finally:
        address = ctypes.cast(array, c_void_p).value or 0
        if address:
            _libc.vm_deallocate(task, address, count.value * sizeof(c_uint))
    return rows


def _describe(port: int) -> tuple[int, str | None]:
    identifier = _IdentifierInfo()
    _read_thread(port, _THREAD_IDENTIFIER_INFO, identifier)
    extended = _ExtendedInfo()
    _read_thread(port, _THREAD_EXTENDED_INFO, extended)
    raw = extended.pth_name.split(b"\x00", 1)[0]
    kernel = raw.decode("utf-8", "replace") or None
    return int(identifier.thread_id), kernel


def _read_thread(port: int, flavor: int, info: Structure) -> None:
    # Счётчик — число natural_t, не байт. Так устроен thread_info.
    count = c_uint32(sizeof(info) // 4)
    status = _libc.thread_info(port, flavor, byref(info), byref(count))
    if status != 0:
        raise ServiceError("debug_unavailable", f"thread_info({flavor}) вернул {status}")


def _label(python_name: str | None, kernel_name: str | None) -> str | None:
    if python_name and kernel_name and python_name != kernel_name:
        return f"{python_name} ({kernel_name})"
    return python_name or kernel_name


def _process_cpu() -> float:
    try:
        times = psutil.Process().cpu_times()
    except psutil.Error as error:
        raise ServiceError("debug_unavailable", f"psutil не отдал CPU процесса: {error}") from error
    return float(times.user) + float(times.system)


def _vad_delta(before: tuple[int, float, int], after: tuple[int, float, int], interval_s: float) -> dict:
    calls = max(0, after[0] - before[0])
    seconds = max(0.0, after[1] - before[1])
    return {
        "calls": calls,
        "seconds": round(seconds, 4),
        "per_call_ms": round(seconds / calls * 1000, 3) if calls else None,
        "calls_per_s": round(calls / interval_s, 2) if interval_s > 0 else 0.0,
        "sessions": max(0, after[2] - before[2]),
        "sessions_total": after[2],
    }


def _percent(cpu_s: float, interval_s: float) -> float:
    if interval_s <= 0:
        return 0.0
    return round(cpu_s / interval_s * 100, 1)
