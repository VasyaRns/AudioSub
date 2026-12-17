"""Имена, которые импортируют server, api, main и тесты, остаются на service.index."""

import service.index as index
from service.library import health, journal, text

# server.py, api.py, main.py и тесты. Приватные — PROJECT_STRUCTURE.md.
_CALLERS = (
    "Journal",
    "folder_path",
    "database_path",
    "parse_day",
    "percentile",
    "service_cpu_percent",
)
_PRIVATE = (
    "_ensure",
    "_remember",
    "_delete_session",
    "_delete_all",
    "_session_dict",
    "_session_name",
    "_header",
    "_srt_stamp",
    "_srt_block",
    "_srt_offset",
    "_require_id",
    "_append_text",
    "_fts_query",
    "_parse_phrase",
    "_word_count",
    "_day_start",
    "_disk_free",
    "_usage",
    "_WORD",
    "_AUDIO_FRESH_S",
    "_SCHEMA",
    "_SESSION_SUFFIXES",
    "_STAMP",
    "_SRT_TIME",
)
_TEXT = (
    "parse_day",
    "session_start",
    "phrase_lines",
    "srt_cues",
    "_WORD",
    "_SESSION_SUFFIXES",
    "_STAMP",
    "_SRT_TIME",
    "_session_name",
    "_header",
    "_srt_stamp",
    "_srt_block",
    "_srt_offset",
    "_fts_query",
    "_parse_phrase",
    "_word_count",
    "_day_start",
)


def test_server_api_main_import_the_same_index_names():
    from service import server
    from service.api import create_app
    from service.hub import Hub, disk_free, parse_url
    from service.main import main

    assert server.Journal is index.Journal
    for name in _CALLERS:
        assert getattr(index, name) is not None
    assert callable(create_app)
    assert callable(main)
    assert callable(parse_url)
    assert callable(disk_free)
    assert Hub is not None


def test_private_names_stay_on_index():
    missing = [name for name in _PRIVATE if not hasattr(index, name)]
    assert missing == []


_HEALTH = (
    "percentile",
    "service_cpu_percent",
    "_AUDIO_FRESH_S",
    "_disk_free",
    "_usage",
)


def test_text_names_are_the_library_module():
    for name in _TEXT:
        assert getattr(index, name) is getattr(text, name)


_JOURNAL = (
    "Journal",
    "folder_path",
    "database_path",
    "_SCHEMA",
    "_ensure",
    "_remember",
    "_delete_session",
    "_delete_all",
    "_session_dict",
    "_require_id",
    "_append_text",
)


def test_health_names_are_the_library_module():
    for name in _HEALTH:
        assert getattr(index, name) is getattr(health, name)


def test_journal_names_are_the_library_module():
    for name in _JOURNAL:
        assert getattr(index, name) is getattr(journal, name)


def test_phrase_filters_stay_on_server():
    from service import filters, server

    for name in (
        "is_short_final",
        "is_latin_noise",
        "strip_mixed_latin",
        "is_kept_acknowledgement",
        "is_cyrillic_crumb",
    ):
        assert getattr(server, name) is getattr(filters, name)
