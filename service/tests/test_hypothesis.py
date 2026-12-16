import threading
import time

import pytest

from service.build_id import BUILD
from service.freshness import Freshness, bucket
from service.gate import CancelledInference, RunGate, partial_run
from service.hypothesis import StablePrefix, step_ms, stitch
from service.words import Word


def test_step_is_never_shorter_than_half_a_second():
    assert step_ms(0) == 0
    assert step_ms(320) == 500
    assert step_ms(500) == 500
    assert step_ms(800) == 800


def test_stitch_drops_the_overlapping_words():
    assert stitch("один два три", "три четыре") == "один два три четыре"
    assert stitch("", "только хвост") == "только хвост"
    assert stitch("префикс", "") == "префикс"
    assert stitch("и сам", "И сам проект") == "и сам проект"
    assert stitch("Ну вот ядро", "Дро кор") == "Ну вот ядро кор"
    assert stitch("ну", "Вот ядро") == "ну вот ядро"
    assert stitch("конец.", "Новое") == "конец. Новое"


def test_prefix_keeps_words_outside_the_window_and_leaves_an_eight_second_tail():
    prefix = StablePrefix()
    rate = 16_000
    words = tuple(Word(f"с{index}", index * 0.5, index * 0.5 + 0.4) for index in range(16))
    prefix.remember(0, words)
    origin = prefix.plan(9 * rate, rate)
    # Слова с концом 0,4 и 0,9 с успели выйти из окна в 8 с. 1,4 с ещё внутри хвоста.
    assert origin == pytest.approx(0.9 * rate, abs=1)
    assert prefix.text.split() == ["с0", "с1"]
    assert 9 * rate - origin == pytest.approx(8.1 * rate, abs=1)


def test_age_buckets_and_staleness_percentiles():
    assert bucket(0) == "0-5"
    assert bucket(4.9) == "0-5"
    assert bucket(5) == "5-10"
    assert bucket(24.9) == "20-25"
    assert bucket(25) == "25+"
    stats = Freshness()
    stats.tick(1.0, 0.0, 0.0)
    stats.tick(1.5, 1.0, 0.4)
    stats.partial(1.2, 0.2, 0.3)
    stats.partial(6.0, 0.4, 0.9)
    body = stats.snapshot()
    young = body["buckets"][0]
    assert young["age"] == "0-5"
    assert young["hypotheses"] == 1
    assert young["compute_ms_p50"] == 200.0
    assert young["cpu_percent"] == pytest.approx(40.0)
    assert body["staleness_ms"] == {"p50": 300.0, "p95": 900.0}
    assert body["buckets"][1]["hypotheses"] == 1


def call_as_partial(gate: RunGate, fn):
    # Тот же флаг, что задача гипотезы ставит до to_thread.
    token = partial_run.set(True)
    try:
        return gate.call(fn, None, None)
    finally:
        partial_run.reset(token)


def test_cancel_aborts_the_running_call_and_the_next_one_starts_clean():
    gate = RunGate()
    started = threading.Event()

    def running(_names, _feed, options):
        started.set()
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            if options.terminate:
                raise RuntimeError("terminated")
            time.sleep(0.01)
        return "finished"

    errors: list[BaseException] = []

    def worker() -> None:
        try:
            call_as_partial(gate, running)
        except BaseException as error:  # noqa: BLE001 — тест забирает любое исключение потока
            errors.append(error)

    thread = threading.Thread(target=worker)
    thread.start()
    assert started.wait(1)
    gate.request_cancel()
    gate.wait_idle()
    thread.join(1)
    assert not thread.is_alive()
    assert errors and isinstance(errors[0], RuntimeError)

    def follow(_names, _feed, options):
        assert options.terminate is False
        return "next"

    assert call_as_partial(gate, follow) == "next"


def test_cancel_while_another_call_holds_the_session_drops_the_waiter():
    gate = RunGate()
    started = threading.Event()
    release = threading.Event()

    def blocking(_names, _feed, _options):
        started.set()
        release.wait(2)
        return "first"

    def late(*_args):
        raise AssertionError("отменённый прогон не должен войти в session.run")

    first = threading.Thread(target=lambda: call_as_partial(gate, blocking))
    first.start()
    assert started.wait(1)
    errors: list[BaseException] = []

    def waiter() -> None:
        try:
            call_as_partial(gate, late)
        except BaseException as error:  # noqa: BLE001
            errors.append(error)

    second = threading.Thread(target=waiter)
    second.start()
    time.sleep(0.05)
    gate.request_cancel()
    release.set()
    first.join(1)
    second.join(1)
    assert errors and isinstance(errors[0], CancelledInference)


def test_cancel_does_not_abort_a_running_final():
    gate = RunGate()
    started = threading.Event()
    release = threading.Event()

    def running(_names, _feed, options):
        started.set()
        while not release.is_set():
            if options.terminate:
                raise RuntimeError("terminated")
            time.sleep(0.01)
        if options.terminate:
            raise RuntimeError("terminated")
        return "finished"

    done: list[object] = []

    def worker() -> None:
        try:
            done.append(gate.call(running, None, None))
        except BaseException as error:  # noqa: BLE001 — тест забирает любое исключение потока
            done.append(error)

    thread = threading.Thread(target=worker)
    thread.start()
    assert started.wait(1)
    gate.request_cancel()
    release.set()
    thread.join(1)
    assert not thread.is_alive()
    assert done == ["finished"]


def test_cancel_does_not_drop_a_final_waiting_on_the_lock():
    gate = RunGate()
    started = threading.Event()
    release = threading.Event()
    held: dict[str, object] = {}

    def blocking(_names, _feed, options):
        held["options"] = options
        started.set()
        release.wait(2)
        return "partial"

    def late(_names, _feed, options):
        assert options is not held["options"]
        assert options.terminate is False
        return "final"

    holder = threading.Thread(target=lambda: call_as_partial(gate, blocking))
    holder.start()
    assert started.wait(1)
    done: list[object] = []

    def waiter() -> None:
        try:
            done.append(gate.call(late, None, None))
        except BaseException as error:  # noqa: BLE001
            done.append(error)

    second = threading.Thread(target=waiter)
    second.start()
    try:
        time.sleep(0.05)
        gate.request_cancel()
    finally:
        release.set()
    holder.join(1)
    second.join(1)
    assert not second.is_alive()
    assert getattr(held["options"], "terminate", None) is True
    assert done == ["final"]


def test_build_id_is_the_health_field(tmp_path):
    from service.index import Journal

    journal = Journal(tmp_path / "sub", tmp_path / "index.db", "gigaam-v4-onnx")
    assert journal.health()["build"] == BUILD == "6.7b"
