from collections import deque
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from service.errors import ServiceError

SAMPLE_RATE = 16_000
# Контракт silero_vad.onnx, как его вызывает onnx_asr.models.silero: шаг 512 сэмплов и 64 сэмпла контекста.
HOP = 512
CONTEXT = 64

Probability = Callable[[np.ndarray], float]


@dataclass(frozen=True)
class Phrase:
    start: float
    end: float
    samples: np.ndarray


class SileroVad:
    """Потоковый Silero: состояние RNN и контекст переносятся между шагами."""

    def __init__(self, path: Path) -> None:
        if not path.is_file():
            raise ServiceError("vad_missing", f"Нет файла Silero VAD: {path}")
        import onnxruntime as rt

        try:
            self._session = rt.InferenceSession(str(path), providers=["CPUExecutionProvider"])
        except Exception as error:
            raise ServiceError("vad_load_failed", f"Не удалось загрузить Silero VAD: {error}") from error
        self._sample_rate = np.array(SAMPLE_RATE, dtype=np.int64)
        self._state = np.zeros((2, 1, 128), dtype=np.float32)
        self._context = np.zeros(CONTEXT, dtype=np.float32)

    def __call__(self, hop: np.ndarray) -> float:
        frame = np.concatenate([self._context, hop])[np.newaxis, :]
        output, self._state = self._session.run(
            ["output", "stateN"], {"input": frame, "state": self._state, "sr": self._sample_rate}
        )
        self._context = hop[-CONTEXT:].copy()
        return float(output[0, 0])


class Segmenter:
    """Режет поток PCM s16le на фразы по паузе VAD.

    Лимит длины сам звук не рубит: сервер забирает окно через `overlong` и возвращает
    границу слова через `commit`. Остановка забирает хвост короче шага VAD, его не выбрасываем.
    """

    def __init__(
        self,
        probability: Probability,
        *,
        pause_ms: float = 400,
        max_phrase_s: float = 25,
        threshold: float = 0.5,
        min_speech_ms: float = 250,
        preroll_ms: float = 100,
        tail_ms: float = 100,
    ) -> None:
        self._probability = probability
        self._threshold = threshold
        # Гистерезис как в onnx_asr: речь продолжается, пока вероятность не упадёт на 0.15 ниже порога.
        self._neg_threshold = threshold - 0.15
        self._pause = int(pause_ms * SAMPLE_RATE / 1000)
        self._max_phrase = int(max_phrase_s * SAMPLE_RATE)
        self._min_speech = int(min_speech_ms * SAMPLE_RATE / 1000)
        self._tail = int(tail_ms * SAMPLE_RATE / 1000)
        self._pending = b""
        self._position = 0
        self._preroll: deque[np.ndarray] = deque(maxlen=max(1, round(preroll_ms * SAMPLE_RATE / 1000 / HOP)))
        self._active = False
        self._hops: list[np.ndarray] = []
        self._start = 0
        self._speech_start = 0
        self._speech_end = 0
        self._generation = 0
        # Поколение, для которого границу слова уже не нашли: то же окно не гоняем по кругу.
        self._split_blocked: int | None = None

    def feed(self, pcm: bytes) -> list[Phrase]:
        data = self._pending + pcm
        usable = len(data) - len(data) % (HOP * 2)
        self._pending = data[usable:]
        if not usable:
            return []
        samples = np.frombuffer(data[:usable], dtype="<i2").astype(np.float32) / 32768
        phrases = []
        for offset in range(0, len(samples), HOP):
            phrase = self._step(samples[offset : offset + HOP])
            if phrase is not None:
                phrases.append(phrase)
        return phrases

    def flush(self) -> Phrase | None:
        """Закрывает текущую фразу и забирает сэмплы короче шага VAD. Короткую фразу тоже отдаёт."""
        self._append_pending()
        return self._close(keep_short=True)

    def open_audio(self) -> tuple[int, float, np.ndarray] | None:
        """Копия открытой фразы, если речи уже больше минимума. Состояние не меняет."""

        if not self._active or not self._hops:
            return None
        audio = np.concatenate(self._hops)
        if len(audio) < self._min_speech:
            return None
        return self._generation, self._start / SAMPLE_RATE, audio.copy()

    def overlong(self) -> tuple[int, np.ndarray] | None:
        """Первые `max_phrase` сэмплов открытой фразы, если она уже длиннее лимита. Состояние не меняет."""

        if not self._active or self._split_blocked == self._generation or not self._hops:
            return None
        total = sum(len(hop) for hop in self._hops)
        if total < self._max_phrase:
            return None
        audio = np.concatenate(self._hops)
        return self._generation, audio[: self._max_phrase].copy()

    def block_split(self, generation: int) -> None:
        if generation == self._generation:
            self._split_blocked = generation

    def commit(self, generation: int, sample_count: int) -> tuple[float, float] | None:
        """Отдаёт начало открытой фразы и оставляет хвост активным. Чужое поколение — фразу уже закрыли."""

        if generation != self._generation or not self._active or not self._hops:
            return None
        audio = np.concatenate(self._hops)
        if sample_count <= 0 or sample_count >= len(audio):
            return None
        start_s = self._start / SAMPLE_RATE
        end_s = (self._start + sample_count) / SAMPLE_RATE
        self._hops = [np.ascontiguousarray(audio[sample_count:])]
        self._start += sample_count
        if self._speech_start < self._start:
            self._speech_start = self._start
        if self._speech_end < self._start:
            self._speech_end = self._start
        self._generation += 1
        self._split_blocked = None
        return start_s, end_s

    def _step(self, hop: np.ndarray) -> Phrase | None:
        probability = self._probability(hop)
        hop_start = self._position
        self._position += HOP

        if not self._active:
            if probability < self._threshold:
                self._preroll.append(hop)
                return None
            self._active = True
            self._hops = [*self._preroll, hop]
            self._start = hop_start - len(self._preroll) * HOP
            self._preroll.clear()
            self._speech_start = hop_start
            self._speech_end = self._position
            return None

        self._hops.append(hop)
        speaking = probability >= self._neg_threshold
        if speaking:
            self._speech_end = self._position
        elif self._position - self._speech_end >= self._pause:
            return self._close()
        return None

    def _append_pending(self) -> None:
        """Хвост короче шага не должен пропасть при остановке."""

        if not self._pending:
            return
        count = len(self._pending) // 2
        samples = np.frombuffer(self._pending, dtype="<i2").astype(np.float32) / 32768
        self._pending = b""
        if count == 0:
            return
        if self._active:
            self._hops.append(samples[:count])
            self._position += count
            self._speech_end = self._position
            return
        padded = np.zeros(HOP, dtype=np.float32)
        padded[: min(count, HOP)] = samples[:HOP]
        self._step(padded)

    def _close(self, *, keep_short: bool = False) -> Phrase | None:
        # Поколение меняется сразу: распознавание окна, которое ещё считается, уже не отрежет эту фразу.
        self._generation += 1
        self._split_blocked = None
        if not self._active:
            return None
        self._active = False
        hops, self._hops = self._hops, []
        if not hops:
            return None
        audio = np.concatenate(hops)
        end = min(self._speech_end + self._tail, self._start + len(audio))
        if not keep_short and self._speech_end - self._speech_start < self._min_speech:
            return None
        return Phrase(
            start=self._start / SAMPLE_RATE,
            end=end / SAMPLE_RATE,
            samples=audio[: end - self._start],
        )
