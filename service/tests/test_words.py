import numpy as np

from service.vad import SAMPLE_RATE
from service.words import TimedText, Word, cut_window, split_long, words_from_tokens


def test_tokens_group_into_words_on_leading_space():
    words = words_from_tokens(
        [" По", "работ", "аешь", " с", " рас", "сказ"],
        [0.0, 0.2, 0.4, 0.8, 1.0, 1.2],
    )
    assert [word.text for word in words] == ["Поработаешь", "с", "рассказ"]
    assert words[2].start == 1.0


def test_forced_split_stops_before_partial_word():
    recognized = TimedText(
        "Поработаешь с рассказ",
        (
            Word("Поработаешь", 0.0, 0.8),
            Word("с", 0.9, 1.0),
            Word("рассказ", 1.1, 1.4),
        ),
    )
    text, cut = cut_window(recognized, keep_last=False)
    assert text == "Поработаешь с"
    assert cut == int(round((1.1 - 0.4) * SAMPLE_RATE))


def test_forced_split_does_not_rewind_before_the_window():
    recognized = TimedText(
        "а да",
        (Word("а", 0.0, 0.1), Word("да", 0.2, 0.35)),
    )
    assert cut_window(recognized, keep_last=False) is None


def test_stop_keeps_partial_last_word():
    recognized = TimedText(
        "в прило",
        (Word("в", 0.0, 0.2), Word("прило", 0.3, 0.8)),
    )
    text, cut = cut_window(recognized, keep_last=True)
    assert text == "в прило"
    assert cut is None


def test_split_long_covers_every_sample_and_partial_word_only_at_the_end():
    def recognize(samples: np.ndarray) -> TimedText:
        duration = len(samples) / SAMPLE_RATE
        words = []
        moment = 0.0
        index = 0
        while moment + 0.5 <= duration + 1e-6:
            words.append(Word(f"слово{index}", moment, moment + 0.5))
            moment += 0.5
            index += 1
        if duration - moment > 0.02:
            words.append(Word("обрыв", moment, duration))
        return TimedText(" ".join(word.text for word in words), tuple(words))

    total = int(5.3 * SAMPLE_RATE)
    parts = split_long(np.zeros(total, dtype=np.float32), recognize, int(2.2 * SAMPLE_RATE))
    assert parts[0][0] == 0
    assert parts[-1][1] == total
    for previous, current in zip(parts, parts[1:], strict=False):
        assert previous[1] == current[0]
    assert all("обрыв" not in text for _, _, text in parts[:-1])
    assert "обрыв" in parts[-1][2]
