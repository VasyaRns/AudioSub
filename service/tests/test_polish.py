from service.polish import continue_phrase, polish

# Латинские буквы вперемешку с кириллицей, как в записи 2026-12-14_15-52.
_KOR = "к\u006fр"
_DATA = "\u0434ata"
_ENGINEERING = "\u0438ngi\u043d\u0438\u0440\u0438\u043d\u0433"


def test_space_before_a_mark_goes_away_and_a_decimal_comma_stays():
    assert polish("команда . Вот") == "команда. Вот"
    assert polish("Вроде а , ну, 2,5 года?") == "Вроде а, ну, 2,5 года?"


def test_lookalike_latin_inside_a_russian_word_becomes_cyrillic():
    assert polish(f"ядро {_KOR} продукта") == "ядро кор продукта"
    assert polish("по бэкенду задачки") == "по бэкенду задачки"
    assert polish("Data") == "Data"
    assert polish("дата встречи") == "дата встречи"


def test_every_mixed_word_is_rewritten_on_its_own():
    assert polish(f"фокус больше на {_DATA} {_ENGINEERING}, то есть") == (
        "фокус больше на data inginiring, то есть"
    )
    assert polish(_DATA) == "data"
    # е кириллическая, остальные буквы уже латинские: слово целиком на латинице.
    assert polish("\u0435ngineering") == "engineering"
    assert polish(polish(f"{_DATA} {_ENGINEERING}")) == "data inginiring"


def test_cyrillic_letters_inside_a_mixed_word_follow_the_same_map():
    mixed = "\u0438n\u0436\u0438\u043d\u0438\u0440\u0438\u043d\u0433"
    assert polish(mixed) == "inzhiniring"


def test_repeated_marks_collapse_but_a_cut_off_word_keeps_two_dots():
    assert polish("писылает,,") == "писылает,"
    assert polish("что??") == "что?"
    assert polish("нет!!") == "нет!"
    assert polish("так;;") == "так;"
    assert polish("сло..") == "сло.."
    assert polish("и так....") == "и так..."


def test_cyrillic_capital_after_lowercase_opens_a_word():
    assert polish("планрДа") == "планр Да"
    assert polish("ПблемО") == "ПблемО"
    assert polish("iPhone") == "iPhone"


def test_trailing_one_cyrillic_letter_is_dropped_unless_it_is_a_word():
    assert polish("до тестить её е") == "до тестить её"
    assert polish("я") == "я"
    assert polish("её") == "её"
    assert polish("Д.") == ""


def test_repeat_on_the_boundary_is_dropped_without_case():
    assert continue_phrase("под каждого ученика", "Ученика подготавливаю") == "подготавливаю"
    assert continue_phrase("ученика", "Ученика, дальше") == "дальше"


def test_continuation_is_lowercase_until_the_sentence_ends():
    assert continue_phrase("с вас,", "Хотелось бы") == "хотелось бы"
    assert continue_phrase("тонкости", "Базовые ты") == "базовые ты"
    assert continue_phrase("2,5 года?", "Проработали.") == "Проработали."
    assert continue_phrase("сказал,", "HR ответил") == "HR ответил"
    assert continue_phrase("", "Хотелось") == "Хотелось"
