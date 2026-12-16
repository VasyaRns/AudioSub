import numpy as np

from service.vad import SAMPLE_RATE
from service.words import TimedText, Word, cut_window, sentence_spans, split_long, words_from_tokens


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
    assert all("обрыв" not in text for _, _, text, _words in parts[:-1])
    assert "обрыв" in parts[-1][2]
    assert parts[-1][3][-1].text == "обрыв"
    assert all(words[-1].text != "обрыв" for _, _, _, words in parts[:-1])


def _texts(words: tuple[Word, ...]) -> list[str]:
    return [text for text, _start, _end in sentence_spans(words)]


def test_period_splits_only_when_the_next_word_is_capitalized_or_missing():
    words = (
        Word("его.", 0.1, 0.4),
        Word("Так", 0.5, 0.9),
        Word("тыс.", 1.0, 1.3),
        Word("рублей", 1.4, 1.8),
    )
    spans = sentence_spans(words)
    assert [text for text, _start, _end in spans] == ["его.", "Так тыс. рублей"]
    assert spans[0][1:] == (0.1, 0.4)
    assert spans[1][1:] == (0.5, 1.8)
    assert _texts((Word("его.", 0.0, 0.2),)) == ["его."]
    assert _texts((Word("его.", 0.0, 0.2), Word("так", 0.3, 0.5))) == ["его. так"]


def test_question_and_exclamation_split_without_the_next_word():
    assert _texts((Word("Да?", 0.0, 0.2), Word("так", 0.3, 0.5))) == ["Да?", "так"]
    assert _texts((Word("Нет!", 0.0, 0.2), Word("дальше", 0.3, 0.5))) == ["Нет!", "дальше"]


def test_internal_dot_and_short_abbreviation_do_not_split():
    assert _texts((Word("версия", 0.0, 0.3), Word("2.5", 0.4, 0.6))) == ["версия 2.5"]
    assert _texts((Word("в", 0.0, 0.1), Word("10.30", 0.2, 0.5))) == ["в 10.30"]
    assert _texts((Word("5", 0.0, 0.1), Word("тыс.", 0.2, 0.4), Word("рублей", 0.5, 0.9))) == [
        "5 тыс. рублей"
    ]
    assert _texts((Word("т.", 0.0, 0.1), Word("е.", 0.2, 0.3))) == ["т. е."]


def test_mark_token_and_numeric_period_do_split():
    assert _texts((Word("его", 0.0, 0.4), Word(".", 0.4, 0.45), Word("Так", 0.5, 0.8))) == [
        "его .",
        "Так",
    ]
    assert _texts((Word("10.", 0.0, 0.2), Word("Дальше", 0.3, 0.6))) == ["10.", "Дальше"]
    assert _texts((Word("сло..", 0.0, 0.3), Word("дальше", 0.4, 0.7))) == ["сло.. дальше"]
