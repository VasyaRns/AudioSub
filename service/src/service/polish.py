"""Пунктуация, раскладка и стык соседних финалов. Модель здесь больше не вызывается."""

import re

# Пробел перед знаком оставляет склейка слов, когда ▁ стоит отдельно. «2,5» без пробела не трогаем.
_SPACE_BEFORE_MARK = re.compile(r"\s+([,.;:!?])")
# Латинская буква, которая в русском слове выглядит как кириллица.
_HOMOGLYPH = {
    "o": "о",
    "a": "а",
    "e": "е",
    "p": "р",
    "c": "с",
    "y": "у",
    "x": "х",
    "O": "О",
    "A": "А",
    "E": "Е",
    "P": "Р",
    "C": "С",
    "Y": "У",
    "X": "Х",
}
# Фонетика кириллицы в смешанном слове. Одно правило на любое слово, без списка терминов.
_CYR_TO_LAT = {
    "а": "a",
    "б": "b",
    "в": "v",
    "г": "g",
    "д": "d",
    "е": "e",
    "ё": "e",
    "ж": "zh",
    "з": "z",
    "и": "i",
    "й": "y",
    "к": "k",
    "л": "l",
    "м": "m",
    "н": "n",
    "о": "o",
    "п": "p",
    "р": "r",
    "с": "s",
    "т": "t",
    "у": "u",
    "ф": "f",
    "х": "h",
    "ц": "ts",
    "ч": "ch",
    "ш": "sh",
    "щ": "sch",
    "ъ": "",
    "ы": "y",
    "ь": "",
    "э": "e",
    "ю": "yu",
    "я": "ya",
}
_SENTENCE_END = ".!?…"
_CLOSERS = "\"»'”)]"


def polish(text: str) -> str:
    """Пробел перед знаком, омоним в русском слове, смешанное слово в латиницу."""

    text = " ".join(_SPACE_BEFORE_MARK.sub(r"\1", text).split())
    if not text:
        return ""
    words: list[str] = []
    for token in text.split():
        lead, core, trail = _edges(token)
        words.append(token if not core else lead + _rewrite(core) + trail)
    return " ".join(words)


def continue_phrase(previous: str, text: str) -> str:
    """Снимает повтор на стыке и строчную, если прошлая фраза не кончила предложение."""

    left = previous.split()
    right = text.split()
    if not left:
        return " ".join(right)
    if not right:
        return ""
    overlap = 0
    for size in range(min(len(left), len(right), 12), 0, -1):
        if not all(_key(token) for token in right[:size]):
            continue
        if [_key(token) for token in left[-size:]] == [_key(token) for token in right[:size]]:
            overlap = size
            break
    kept = right[overlap:]
    if not kept:
        return ""
    if not _ends_sentence(previous):
        kept[0] = _lowercase_first(kept[0])
    return " ".join(kept)


def _rewrite(core: str) -> str:
    latin = [char for char in core if _is_latin(char)]
    if not latin or not any(_is_cyrillic(char) for char in core):
        return core
    if all(char in _HOMOGLYPH for char in latin):
        return core.translate(str.maketrans(_HOMOGLYPH))
    return _to_latin(core)


def _to_latin(core: str) -> str:
    out: list[str] = []
    for char in core:
        if _is_latin(char) or char.isdigit():
            out.append(char)
            continue
        mapped = _CYR_TO_LAT.get(char.lower())
        if mapped is None:
            if char.isalnum():
                out.append(char)
            continue
        if char.isupper() and mapped:
            mapped = mapped[0].upper() + mapped[1:]
        out.append(mapped)
    return "".join(out)


def _lowercase_first(token: str) -> str:
    lead, core, trail = _edges(token)
    letters = [char for char in core if char.isalpha()]
    if len(letters) >= 2 and all(char.isupper() for char in letters):
        return token
    chars = list(core)
    for index, char in enumerate(chars):
        if char.isalpha():
            chars[index] = char.lower()
            break
    return lead + "".join(chars) + trail


def _ends_sentence(text: str) -> bool:
    stripped = text.rstrip()
    while stripped and stripped[-1] in _CLOSERS:
        stripped = stripped[:-1].rstrip()
    return bool(stripped) and stripped[-1] in _SENTENCE_END


def _key(token: str) -> str:
    _lead, core, _trail = _edges(token)
    return core.casefold()


def _edges(token: str) -> tuple[str, str, str]:
    start = 0
    end = len(token)
    while start < end and not token[start].isalnum():
        start += 1
    while end > start and not token[end - 1].isalnum():
        end -= 1
    return token[:start], token[start:end], token[end:]


def _is_cyrillic(char: str) -> bool:
    return "\u0400" <= char <= "\u04ff"


def _is_latin(char: str) -> bool:
    return char.isascii() and char.isalpha()
