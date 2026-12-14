"""Хвост открытой фразы: подтверждённый префикс модель больше не видит."""

from service.words import Word

SAMPLE_RATE = 16_000
# Пересчитываем только этот хвост. Чуть длиннее — если слово не кончилось ровно на границе.
WINDOW_S = 8.0
TAIL_SLACK_S = 2.0
MIN_STEP_MS = 500


def step_ms(configured: int) -> int:
    """0 выключает гипотезы. Любой положительный шаг не короче 500 мс."""

    if configured <= 0:
        return 0
    return max(MIN_STEP_MS, configured)


def stitch(prefix: str, tail: str) -> str:
    """Склеивает префикс и новый хвост. Общее окончание не повторяется."""

    left = prefix.split()
    right = tail.split()
    if not left:
        return " ".join(right)
    if not right:
        return " ".join(left)
    overlap = 0
    for size in range(min(len(left), len(right), 12), 0, -1):
        if left[-size:] == right[:size]:
            overlap = size
            break
    return " ".join(left + right[overlap:])


class StablePrefix:
    """Слова, чей звук уже вышел из окна, заморожены. В модель уходит только хвост."""

    def __init__(self) -> None:
        self.text = ""
        self.end = 0
        self.origin = 0
        self.words: tuple[Word, ...] = ()

    def reset(self) -> None:
        self.text = ""
        self.end = 0
        self.origin = 0
        self.words = ()

    def plan(self, audio_len: int, sample_rate: int = SAMPLE_RATE) -> int:
        """Сколько сэмплов от начала фразы не пересчитывать. Хвост после этой точки."""

        window = int(WINDOW_S * sample_rate)
        slack = int(TAIL_SLACK_S * sample_rate)
        self._commit(max(0, audio_len - window), sample_rate)
        origin = self.end
        if audio_len - origin > window + slack:
            origin = max(self.end, audio_len - window)
        return origin

    def remember(self, origin: int, words: tuple[Word, ...] | list[Word]) -> None:
        """Таймкоды последней гипотезы. Они относительны к `origin` внутри фразы."""

        self.origin = origin
        self.words = tuple(words)

    def _commit(self, horizon: int, sample_rate: int) -> None:
        if not self.words or self.end >= horizon:
            return
        taken: list[str] = []
        new_end = self.end
        for word in self.words:
            text = word.text.strip()
            if not text:
                continue
            absolute = self.origin + int(round(word.end * sample_rate))
            if absolute <= new_end:
                continue
            if absolute > horizon:
                break
            taken.append(text)
            new_end = absolute
        if not taken:
            return
        self.text = stitch(self.text, " ".join(taken))
        self.end = new_end
