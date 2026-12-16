"""Граница слова для длинной фразы. Режем текст здесь, а не по числу сэмплов."""

from collections.abc import Callable
from dataclasses import dataclass

import numpy as np

SAMPLE_RATE = 16_000
# Таймкод токена у GigaAM раньше звука. Короткое слово на границе дослышивает следующее окно.
OVERLAP_S = 0.4


@dataclass(frozen=True)
class Word:
    text: str
    start: float
    end: float


@dataclass(frozen=True)
class TimedText:
    text: str
    words: tuple[Word, ...]


TimedRecognize = Callable[[np.ndarray], TimedText]


def words_from_tokens(tokens: list[str], timestamps: list[float]) -> list[Word]:
    """Токен с пробелом в начале (▁ в словаре GigaAM) открывает новое слово."""

    words: list[Word] = []
    buf: list[str] = []
    start: float | None = None
    end: float | None = None

    def flush() -> None:
        nonlocal buf, start, end
        text = "".join(buf).strip()
        if text and start is not None:
            words.append(Word(text, start, end if end is not None else start))
        buf = []
        start = None
        end = None

    for token, stamp in zip(tokens, timestamps, strict=False):
        if token[:1].isspace() and buf:
            flush()
        if start is None and token.strip():
            start = float(stamp)
        buf.append(token)
        if token.strip():
            end = float(stamp)
    flush()
    return words


def cut_window(
    recognized: TimedText,
    *,
    keep_last: bool,
    sample_rate: int = SAMPLE_RATE,
) -> tuple[str, int | None] | None:
    """Текст окна и сколько сэмплов от его начала забрать.

    `keep_last` — пауза или остановка: последнее слово уже договорено, хвост не выкидываем.
    Иначе окно упёрлось в лимит модели, последнее слово могло оборваться, его оставляем следующему окну.
    Звук режется на 0,4 с раньше этого слова: таймкод токена раньше звука, и короткое слово иначе выпадает.
    """

    if keep_last:
        text = " ".join(recognized.text.split())
        if not text:
            return None
        return text, None
    spoken = [word for word in recognized.words if any(char.isalnum() for char in word.text)]
    if len(spoken) < 2:
        return None
    boundary = spoken[-1].start
    kept = [word.text for word in recognized.words if word.start < boundary and word.text.strip()]
    text = " ".join(kept).strip()
    if not text:
        return None
    cut = int(round((boundary - OVERLAP_S) * sample_rate))
    if cut <= 0:
        return None
    return text, cut


def split_long(
    samples: np.ndarray,
    recognize: TimedRecognize,
    max_samples: int,
) -> list[tuple[int, int, str]]:
    """Режет уже закрытую фразу длиннее лимита. Куски покрывают все сэмплы, последний держит хвост."""

    if max_samples <= 0:
        raise ValueError("max_samples должен быть больше нуля")
    total = len(samples)
    if total == 0:
        return []
    parts: list[tuple[int, int, str]] = []
    offset = 0
    for _ in range(64):
        if offset >= total:
            break
        window_n = min(max_samples, total - offset)
        final = offset + window_n >= total
        recognized = recognize(samples[offset : offset + window_n])
        if final:
            text = " ".join(recognized.text.split())
            if text:
                parts.append((offset, total, text))
            break
        cut = cut_window(recognized, keep_last=False)
        if cut is None or cut[1] is None or cut[1] <= 0 or cut[1] >= window_n:
            # В окне нет второй границы слова. Не сдвигаем её в середину токена:
            # этот кусок дочитывается, когда фраза закроется и окно станет последним.
            text = " ".join(recognized.text.split())
            if text:
                parts.append((offset, offset + window_n, text))
            offset += window_n
            continue
        text, count = cut
        parts.append((offset, offset + count, text))
        offset += count
    return parts
