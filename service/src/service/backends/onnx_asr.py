import wave
from dataclasses import dataclass
from pathlib import Path

from service.errors import ServiceError
from service.words import TimedText, words_from_tokens

DEFAULT_PROVIDERS = ["CPUExecutionProvider"]
# Окно 8 с и шаг 500 мс. Сравнение 2/3/4/6 потоков и spin 0/1000 мкс — в docs/PERF.md.
# Минимум CPU при выполненной свежести: 2 потока, spin выключен. VAD этот модуль не трогает.
ASR_INTRA_OP_THREADS = 2
ASR_SPIN_US = 0


@dataclass(frozen=True)
class TranscribeResult:
    text: str
    audio_s: float
    load_s: float
    recognize_s: float


class OnnxAsrBackend:
    """Локальный каталог onnx-asr. Сеть не используется: папка проверяется до импорта."""

    name = "onnx-asr"

    def load(self, entry) -> None:
        _require_directory(entry.resolved_path())
        _load_model(entry)

    def transcribe_file(self, entry, wav: Path) -> TranscribeResult:
        directory = entry.resolved_path()
        _require_directory(directory)
        audio_s = _wav_seconds(wav)
        import time

        started = time.perf_counter()
        model = _load_model(entry)
        load_s = time.perf_counter() - started
        started = time.perf_counter()
        text = model.recognize(str(wav))
        recognize_s = time.perf_counter() - started
        if not isinstance(text, str):
            raise ServiceError("model_load_failed", "Модель вернула не текст")
        return TranscribeResult(text, audio_s, load_s, recognize_s)

    def recognizer(self, entry):
        """Модель грузится один раз; функция принимает моно float32 16 кГц в диапазоне [-1, 1]."""
        recognize, _ = self.stream_recognizers(entry)
        return recognize

    def stream_recognizers(self, entry):
        """Текст и тот же проход с таймкодами токенов: по ним длинная фраза режется на словах."""
        _require_directory(entry.resolved_path())
        model = _load_model(entry)
        stamped = model.with_timestamps()

        def recognize(samples) -> str:
            text = model.recognize(samples, sample_rate=16_000)
            if not isinstance(text, str):
                raise ServiceError("model_load_failed", "Модель вернула не текст")
            return text

        def timed(samples) -> TimedText:
            result = stamped.recognize(samples, sample_rate=16_000)
            text = result.text if isinstance(result.text, str) else ""
            tokens = list(result.tokens or [])
            times = [float(item) for item in (result.timestamps or [])]
            return TimedText(text, tuple(words_from_tokens(tokens, times)))

        return recognize, timed


def _require_directory(path: Path) -> None:
    if not path.is_dir():
        raise ServiceError("model_dir_missing", f"Папка не найдена: {path}")


def _wav_seconds(wav: Path) -> float:
    try:
        with wave.open(str(wav)) as handle:
            frames = handle.getnframes()
            rate = handle.getframerate()
            raw = handle.readframes(frames)
    except (wave.Error, FileNotFoundError, OSError) as error:
        raise ServiceError("audio_empty", f"Не удалось прочитать WAV: {error}") from error
    # any(raw) ложно и для пустого файла, и для записи из одних нулей.
    if frames == 0 or rate == 0 or not any(raw):
        raise ServiceError("audio_empty", "В записи нет звука")
    return frames / rate


def _load_model(entry):
    import onnx_asr
    from onnx_asr.utils import ModelLoadingError

    options = entry.options
    model_name = options.get("model")
    if not isinstance(model_name, str) or not model_name:
        raise ServiceError("invalid_registry", f"В записи {entry.id} нет options.model")
    providers = options.get("providers") or list(DEFAULT_PROVIDERS)
    if isinstance(providers, str) or not all(isinstance(item, str) for item in providers):
        raise ServiceError("invalid_registry", f"options.providers у {entry.id} должен быть списком строк")
    from service.gate import GATE
    from service.ort import cpu_session_options

    try:
        model = onnx_asr.load_model(
            model_name,
            entry.resolved_path(),
            quantization=options.get("quantization"),
            providers=list(providers),
            sess_options=cpu_session_options(
                intra_op_threads=ASR_INTRA_OP_THREADS,
                spin_us=ASR_SPIN_US,
            ),
        )
    except ModelLoadingError as error:
        raise ServiceError("model_load_failed", str(error)) from error
    except Exception as error:
        # Испорченные веса или словарь падают внутри onnx-asr и onnxruntime произвольными исключениями.
        raise ServiceError("model_load_failed", f"{type(error).__name__}: {error}") from error
    GATE.bind(model)
    return model
