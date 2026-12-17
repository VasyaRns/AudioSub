"""Чистые правила фразы: что писать в файл. Кадр сокета отсюда не собирается."""

from collections.abc import Collection


def is_short_final(text: str, start: float, end: float) -> bool:
    """Финал короче 0,4 с или короче двух символов. В файл и базу он не пишется."""

    if len(text) < 2:
        return True
    return end - start < 0.4


# Строчное латинское слово из 1–2 букв в русской фразе. Эти остаются: это термины, не шум.
_SHORT_LATIN_KEEP = frozenset({"ok", "go", "id", "pr", "ci", "qa", "ui", "ux"})
# Короткое согласие пишем в файл, даже если кусок короче 0,4 с.
_ACK = frozenset(
    {"да", "ну", "не", "вот", "ага", "угу", "я", "ты", "мы", "он", "вы", "а", "и", "но", "ок"}
)
# Одна-две кириллические буквы, которые бывают целой фразой. «Де» и «Та» сюда не входят.
_CRUMB_KEEP = frozenset(
    {
        "да",
        "ну",
        "не",
        "я",
        "ты",
        "мы",
        "он",
        "вы",
        "а",
        "и",
        "но",
        "то",
        "уж",
        "ой",
        "ок",
        "её",
        "ее",
        "бы",
        "же",
        "ли",
        "во",
        "ко",
        "со",
        "об",
        "до",
        "по",
        "из",
        "на",
        "от",
        "за",
    }
)


def is_latin_noise(text: str, keep: Collection[str] = ()) -> bool:
    """Короткая латинская фраза. Не пишем, если это не термин из глоссария.

    До двух слов и шести букв, либо до четырёх слов, когда в каждом не больше четырёх букв.
    Слово с заглавной от четырёх букв и аббревиатура от трёх заглавных остаются.
    """

    tokens = text.split()
    if not tokens or len(tokens) > 4:
        return False
    letters = [char for char in text if char.isalpha()]
    if not letters or any(not char.isascii() for char in letters):
        return False
    plain = _without_outer_marks(text)
    if any(_without_outer_marks(item) == plain for item in keep):
        return False
    if _keeps_latin_shape(tokens):
        return False
    if len(tokens) <= 2 and len(letters) <= 6:
        return True
    return all(1 <= _letter_count(token) <= 4 for token in tokens)


def strip_mixed_latin(text: str, keep: Collection[str] = ()) -> str:
    """В русской фразе снимает строчное латинское слово из одной-двух букв."""

    tokens = text.split()
    if not _mixed_script(tokens):
        return " ".join(tokens)
    kept = {_without_outer_marks(item) for item in keep}
    kept.update(_SHORT_LATIN_KEEP)
    stayed = [token for token in tokens if not _short_lower_latin(token, kept)]
    return " ".join(stayed)


def is_kept_acknowledgement(text: str) -> bool:
    """Одно слово из списка согласий. Его пишем, даже если звук короче 0,4 с."""

    tokens = text.split()
    if len(tokens) != 1:
        return False
    core = _core_case(tokens[0])
    if not core or any(not _is_cyrillic(char) for char in core):
        return False
    return core.casefold() in _ACK


def is_cyrillic_crumb(text: str) -> bool:
    """Одно слово из одной-двух кириллических букв, которого нет в коротком списке."""

    tokens = text.split()
    if len(tokens) != 1:
        return False
    core = _core_case(tokens[0])
    letters = [char for char in core if char.isalpha()]
    if len(letters) != len(core) or not 1 <= len(letters) <= 2:
        return False
    if any(not _is_cyrillic(char) for char in letters):
        return False
    return "".join(letters).casefold() not in _CRUMB_KEEP


def _keeps_latin_shape(tokens: list[str]) -> bool:
    for token in tokens:
        core = _core_case(token)
        if not core.isascii() or not core.isalpha():
            continue
        if len(core) >= 3 and core.isupper():
            return True
        if len(core) >= 4 and core[0].isupper() and core[1:].islower():
            return True
    return False


def _mixed_script(tokens: list[str]) -> bool:
    has_cyrillic = False
    has_latin = False
    for token in tokens:
        for char in token:
            if _is_cyrillic(char):
                has_cyrillic = True
            elif char.isascii() and char.isalpha():
                has_latin = True
    return has_cyrillic and has_latin


def _short_lower_latin(token: str, keep: set[str]) -> bool:
    core = _core_case(token)
    if not core.isascii() or not core.isalpha() or not core.islower() or len(core) > 2:
        return False
    return core.casefold() not in keep


def _letter_count(token: str) -> int:
    return sum(1 for char in token if char.isalpha())


def _core_case(token: str) -> str:
    chars = list(token.strip())
    while chars and not chars[0].isalnum():
        del chars[0]
    while chars and not chars[-1].isalnum():
        del chars[-1]
    return "".join(chars)


def _is_cyrillic(char: str) -> bool:
    return "\u0400" <= char <= "\u04ff"


def _without_outer_marks(text: str) -> str:
    chars = list(text.strip())
    while chars and not chars[0].isalnum():
        del chars[0]
    while chars and not chars[-1].isalnum():
        del chars[-1]
    return "".join(chars).casefold()
