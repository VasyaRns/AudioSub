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


_CLOSERS = "\"»'”)]"


def sentence_spans(words: tuple[Word, ...] | list[Word]) -> list[tuple[str, float, float]]:
    """Куски по концу предложения. Время — первое и последнее слово куска."""

    spoken = [word for word in words if word.text.strip()]
    if not spoken:
        return []
    groups: list[list[Word]] = []
    current: list[Word] = []
    for index, word in enumerate(spoken):
        current.append(word)
        nxt = spoken[index + 1] if index + 1 < len(spoken) else None
        if _sentence_end(word.text, None if nxt is None else nxt.text):
            groups.append(current)
            current = []
    if current:
        groups.append(current)
    return [
        (" ".join(word.text.strip() for word in group), group[0].start, group[-1].end)
        for group in groups
    ]


def _sentence_end(text: str, following: str | None) -> bool:
    raw = text.strip()
    while raw and raw[-1] in _CLOSERS:
        raw = raw[:-1].rstrip()
    if not raw:
        return False
    mark = raw[-1]
    letters = [char for char in raw if char.isalpha()]
    digits = [char for char in raw if char.isdigit()]
    if mark in "?!":
        return True
    if not letters:
        if not any(char.isalnum() for char in raw):
            return True
        return bool(digits) and mark in ".…"
    if mark not in ".…" or len(letters) < 3:
        return False
    if following is None:
        return True
    return _starts_with_capital(following)


def _starts_with_capital(text: str) -> bool:
    for char in text.strip():
        if char.isalpha():
            return char.isupper()
        if char.isalnum():
            return False
    return False


def words_before_last(recognized: TimedText) -> tuple[Word, ...]:
    """Слова окна без последнего: его звук ещё мог оборваться."""

    spoken = [word for word in recognized.words if any(char.isalnum() for char in word.text)]
    if len(spoken) < 2:
        return ()
    boundary = spoken[-1].start
    return tuple(word for word in recognized.words if word.text.strip() and word.start < boundary)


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
    kept = words_before_last(recognized)
    if not kept:
        return None
    spoken = [word for word in recognized.words if any(char.isalnum() for char in word.text)]
    boundary = spoken[-1].start
    text = " ".join(word.text for word in kept).strip()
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
) -> list[tuple[int, int, str, tuple[Word, ...]]]:
    """Режет уже закрытую фразу длиннее лимита. Куски покрывают все сэмплы, последний держит хвост."""

    if max_samples <= 0:
        raise ValueError("max_samples должен быть больше нуля")
    total = len(samples)
    if total == 0:
        return []
    parts: list[tuple[int, int, str, tuple[Word, ...]]] = []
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
                parts.append((offset, total, text, tuple(recognized.words)))
            break
        cut = cut_window(recognized, keep_last=False)
        if cut is None or cut[1] is None or cut[1] <= 0 or cut[1] >= window_n:
            # В окне нет второй границы слова. Не сдвигаем её в середину токена:
            # этот кусок дочитывается, когда фраза закроется и окно станет последним.
            text = " ".join(recognized.text.split())
            if text:
                parts.append((offset, offset + window_n, text, tuple(recognized.words)))
            offset += window_n
            continue
        text, count = cut
        parts.append((offset, offset + count, text, words_before_last(recognized)))
        offset += count
    return parts
