"""Один прогон ASR за раз. Terminate достаётся только гипотезе; финал ждёт сессию и идёт со своим RunOptions."""

import contextvars
import threading

# Задача гипотезы ставит флаг до to_thread: копия контекста видна в session.run.
# Финал флаг не ставит, поэтому request_cancel его прогон не обрывает.
partial_run: contextvars.ContextVar[bool] = contextvars.ContextVar("audiosub_partial_run", default=False)


class CancelledInference(Exception):
    """Финал закрыл фразу, пока гипотеза ещё не вошла в session.run."""


class RunGate:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._run_lock = threading.Lock()
        self._idle = threading.Event()
        self._idle.set()
        self._epoch = 0
        self._inflight = 0
        # Истина, только пока в session.run сидит гипотеза. Финал этот флаг не поднимает.
        self._inflight_partial = False
        self._options = None
        self._wrapped: set[int] = set()

    def bind(self, root: object) -> None:
        """Оборачивает session.run у всех InferenceSession внутри модели. VAD сюда не передаётся."""

        import onnxruntime as rt

        seen: set[int] = set()
        stack = [root]
        while stack:
            obj = stack.pop()
            marker = id(obj)
            if marker in seen:
                continue
            seen.add(marker)
            if isinstance(obj, rt.InferenceSession):
                self._wrap(obj)
                continue
            module = type(obj).__module__
            if module.startswith("numpy"):
                continue
            try:
                values = vars(obj).values()
            except TypeError:
                continue
            for value in values:
                if isinstance(value, (str, bytes, int, float, bool, type(None))):
                    continue
                stack.append(value)

    def request_cancel(self) -> None:
        """Гипотеза, которая уже считает, выходит из session.run. Финал идёт со своим RunOptions."""

        with self._lock:
            self._epoch += 1
            if self._inflight_partial and self._options is not None and self._inflight:
                self._options.terminate = True
                self._options = self._new_options()

    def wait_idle(self) -> None:
        self._idle.wait()

    def call(self, original, output_names, input_feed):
        partial = partial_run.get()
        if partial:
            with self._lock:
                epoch = self._epoch
                options = self._options
                if options is None:
                    options = self._options = self._new_options()
        else:
            # Общий RunOptions финалу нельзя: terminate на нём стёр бы уже посчитанный текст.
            options = self._new_options()
        self._run_lock.acquire()
        try:
            with self._lock:
                if partial:
                    if epoch != self._epoch:
                        raise CancelledInference()
                    options = self._options
                self._inflight += 1
                self._inflight_partial = partial
                self._idle.clear()
            try:
                return original(output_names, input_feed, options)
            finally:
                with self._lock:
                    self._inflight -= 1
                    self._inflight_partial = False
                    if self._inflight == 0:
                        self._idle.set()
        finally:
            self._run_lock.release()

    def _wrap(self, session) -> None:
        if id(session) in self._wrapped:
            return
        self._wrapped.add(id(session))
        original = session.run
        gate = self

        def run(output_names, input_feed, run_options=None):
            if run_options is not None:
                return original(output_names, input_feed, run_options)
            return gate.call(original, output_names, input_feed)

        session.run = run

    @staticmethod
    def _new_options():
        import onnxruntime as rt

        return rt.RunOptions()


# Один затвор на процесс: и гипотеза, и финал идут в ту же сессию ASR.
GATE = RunGate()
