import json
import sys
import wave
from io import StringIO
from pathlib import Path

import pytest

from service.main import main

EXAMPLE = """\
active = "alpha"
# keep me

[models.alpha]
kind = "offline"
language = "ru"
backend = "onnx-asr"
path = "/tmp/alpha"

[models.alpha.options]
model = "gigaam-v3-e2e-ctc"
"""


@pytest.fixture
def registry(tmp_path, monkeypatch):
    path = tmp_path / "models.toml"
    monkeypatch.setenv("AUDIOSUB_MODELS", str(path))
    return path


def invoke(args):
    stdout, stderr = StringIO(), StringIO()
    from contextlib import redirect_stderr, redirect_stdout

    with redirect_stdout(stdout), redirect_stderr(stderr):
        code = main(args)
    lines = [line for line in stdout.getvalue().splitlines() if line.strip()]
    assert len(lines) == 1, stdout.getvalue()
    return code, json.loads(lines[0]), stderr.getvalue()


def write_wav(path: Path, payload: bytes) -> None:
    with wave.open(str(path), "w") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(16_000)
        handle.writeframes(payload)


class FakeModel:
    def recognize(self, wav):
        return "текст"


@pytest.fixture
def fake_load(monkeypatch):
    import onnx_asr

    calls = []

    def load(model, path, quantization=None, providers=None, **kwargs):
        calls.append(
            {
                "model": model,
                "path": Path(path),
                "quantization": quantization,
                "providers": list(providers) if providers is not None else None,
                "sess_options": kwargs.get("sess_options"),
            }
        )
        return FakeModel()

    monkeypatch.setattr(onnx_asr, "load_model", load)
    return calls


def test_empty_registry(registry):
    code, body, _ = invoke(["models", "list", "--json"])
    assert code == 0
    assert body == {"ok": True, "active": "", "models": []}


def test_list_does_not_import_onnx_asr(registry):
    import os
    import subprocess

    script = (
        "import sys\n"
        "from service.main import main\n"
        "main(['models', 'list', '--json'])\n"
        "raise SystemExit(0 if 'onnx_asr' not in sys.modules else 2)\n"
    )
    completed = subprocess.run([sys.executable, "-c", script], env=os.environ.copy(), capture_output=True, text=True)
    assert completed.returncode == 0, completed.stderr


def test_required_field(registry):
    registry.write_text('active = "alpha"\n\n[models.alpha]\nkind = "offline"\nlanguage = "ru"\nbackend = "onnx-asr"\n')
    code, body, _ = invoke(["models", "list", "--json"])
    assert code == 1
    assert body["error"]["code"] == "invalid_registry"


def test_unknown_active(registry):
    registry.write_text(EXAMPLE.replace('active = "alpha"', 'active = "missing"'))
    code, body, _ = invoke(["models", "list", "--json"])
    assert code == 1
    assert body["error"]["code"] == "invalid_registry"
    assert "missing" in body["error"]["message"]


def test_unknown_backend(registry):
    registry.write_text(EXAMPLE.replace('backend = "onnx-asr"', 'backend = "http"'))
    code, body, _ = invoke(["models", "list", "--json"])
    assert code == 1
    assert body["error"]["code"] == "invalid_registry"
    assert "http" in body["error"]["message"]


@pytest.mark.parametrize("source", ["api"])
def test_deferred_source(registry, source):
    registry.write_text(EXAMPLE.replace("[models.alpha.options]", f'source = "{source}"\n\n[models.alpha.options]'))
    code, body, _ = invoke(["models", "list", "--json"])
    assert code == 1
    assert body["error"]["code"] == "not_in_this_stage"
    assert source in body["error"]["message"]


def test_huggingface_source_uses_local_files(registry, tmp_path, fake_load):
    folder = tmp_path / "weights"
    folder.mkdir()
    (folder / "model.onnx").write_bytes(b"x")
    text = EXAMPLE.replace("/tmp/alpha", str(folder)).replace(
        "[models.alpha.options]",
        'source = "huggingface"\nrevision = "abc"\n\n[models.alpha.options]',
    )
    registry.write_text(text)
    code, body, _ = invoke(["models", "list", "--json"])
    assert code == 0
    assert body["models"][0]["source"] == "huggingface"
    assert body["models"][0]["revision"] == "abc"
    wav = tmp_path / "speech.wav"
    write_wav(wav, b"\x01\x00")
    code, transcribed, _ = invoke(["transcribe", str(wav), "--json"])
    assert code == 0
    assert transcribed["text"] == "текст"
    assert fake_load


def test_streaming_is_rejected_on_use(registry, tmp_path):
    folder = tmp_path / "weights"
    folder.mkdir()
    text = EXAMPLE.replace('kind = "offline"', 'kind = "streaming"').replace("/tmp/alpha", str(folder))
    registry.write_text(text)
    wav = tmp_path / "speech.wav"
    write_wav(wav, b"\x01\x00")
    code, body, _ = invoke(["transcribe", str(wav), "--json"])
    assert code == 1
    assert body["error"]["code"] == "not_in_this_stage"
    assert "Потоковое" in body["error"]["message"]


def test_invalid_toml(registry):
    registry.write_text("active = [\n")
    code, body, _ = invoke(["models", "list", "--json"])
    assert code == 1
    assert body["error"]["code"] == "invalid_registry"


def test_use_changes_only_active_and_keeps_comment(registry):
    text = EXAMPLE + """
[models.beta]
kind = "offline"
language = "ru"
backend = "onnx-asr"
path = "/tmp/beta"

[models.beta.options]
model = "gigaam-v3-e2e-ctc"
"""
    registry.write_text(text)
    code, body, _ = invoke(["models", "use", "beta", "--json"])
    assert code == 0
    assert body["active"] == "beta"
    saved = registry.read_text()
    assert "# keep me" in saved
    assert 'active = "beta"' in saved
    assert 'path = "/tmp/alpha"' in saved
    assert 'path = "/tmp/beta"' in saved


def test_add_slug_and_single_entry(registry, tmp_path, fake_load):
    folder = tmp_path / "My Model v3"
    folder.mkdir()
    code, body, _ = invoke(
        ["models", "add", "--path", str(folder), "--model", "gigaam-v3-e2e-ctc", "--quantization", "int8", "--json"]
    )
    assert code == 0
    assert body["id"] == "my-model-v3"
    assert body["reused"] is False
    saved = registry.read_text()
    assert saved.count("[models.my-model-v3]\n") == 1
    assert 'quantization = "int8"' in saved
    assert fake_load[0]["path"] == folder
    assert fake_load[0]["model"] == "gigaam-v3-e2e-ctc"
    assert fake_load[0]["quantization"] == "int8"
    assert fake_load[0]["providers"] == ["CPUExecutionProvider"]
    import onnxruntime as rt

    from service.backends.onnx_asr import ASR_INTRA_OP_THREADS

    options = fake_load[0]["sess_options"]
    assert options.intra_op_num_threads == ASR_INTRA_OP_THREADS
    assert options.inter_op_num_threads == 1
    assert options.execution_mode == rt.ExecutionMode.ORT_SEQUENTIAL
    assert options.get_session_config_entry("session.intra_op.allow_spinning") == "0"

    code, again, _ = invoke(
        ["models", "add", "--path", str(folder), "--model", "gigaam-v3-e2e-ctc", "--json"]
    )
    assert code == 0
    assert again["reused"] is True
    assert registry.read_text().count("[models.my-model-v3]\n") == 1
    assert len(fake_load) == 1


def test_add_same_id_other_path(registry, tmp_path, fake_load):
    first = tmp_path / "My Model v3"
    second = tmp_path / "other"
    first.mkdir()
    second.mkdir()
    invoke(["models", "add", "--path", str(first), "--model", "gigaam-v3-e2e-ctc", "--json"])
    before = registry.read_text()
    code, body, _ = invoke(
        ["models", "add", "--id", "my-model-v3", "--path", str(second), "--model", "gigaam-v3-e2e-ctc", "--json"]
    )
    assert code == 1
    assert body["error"]["code"] == "id_exists"
    assert registry.read_text() == before


def test_add_failed_load_does_not_write(registry, tmp_path, monkeypatch):
    import onnx_asr
    from onnx_asr.utils import ModelFileNotFoundError

    def boom(*args, **kwargs):
        raise ModelFileNotFoundError("v3_e2e_ctc.int8.onnx", tmp_path)

    monkeypatch.setattr(onnx_asr, "load_model", boom)
    folder = tmp_path / "weights"
    folder.mkdir()
    code, body, _ = invoke(["models", "add", "--path", str(folder), "--model", "gigaam-v3-e2e-ctc", "--json"])
    assert code == 1
    assert body["error"]["code"] == "model_load_failed"
    assert "v3_e2e_ctc.int8.onnx" in body["error"]["message"]
    assert not registry.exists()


def test_corrupted_files_fail_check_load(registry, tmp_path):
    folder = tmp_path / "weights"
    folder.mkdir()
    (folder / "v3_e2e_ctc.int8.onnx").write_bytes(b"\x00" * 1000)
    (folder / "v3_e2e_ctc_vocab.txt").write_text("broken\n")
    registry.write_text(EXAMPLE.replace("/tmp/alpha", str(folder)))
    code, body, _ = invoke(["models", "check", "--json"])
    assert code == 0 and body["ok"]
    code, body, _ = invoke(["models", "check", "--load", "--json"])
    assert code == 1
    assert body["error"]["code"] == "model_load_failed"


def test_missing_directory_does_not_load(registry, tmp_path, fake_load):
    missing = tmp_path / "absent"
    registry.write_text(EXAMPLE.replace("/tmp/alpha", str(missing)))
    wav = tmp_path / "speech.wav"
    write_wav(wav, b"\x01\x00")
    code, body, _ = invoke(["transcribe", str(wav), "--json"])
    assert code == 1
    assert body["error"]["code"] == "model_dir_missing"
    assert fake_load == []


def test_providers_override_and_timings(registry, tmp_path, fake_load):
    folder = tmp_path / "weights"
    folder.mkdir()
    (folder / "model.onnx").write_bytes(b"x")
    text = EXAMPLE.replace("/tmp/alpha", str(folder))
    text += 'providers = ["CoreMLExecutionProvider"]\n'
    registry.write_text(text)
    wav = tmp_path / "speech.wav"
    write_wav(wav, b"\x01\x00" * 160)
    code, body, _ = invoke(["transcribe", str(wav), "--json"])
    assert code == 0
    assert body["text"] == "текст"
    assert body["model"] == "alpha"
    assert body["audio_s"] == 0.01
    assert "load_s" in body and "recognize_s" in body
    assert fake_load[0]["providers"] == ["CoreMLExecutionProvider"]
    assert fake_load[0]["path"] == folder


@pytest.mark.parametrize("payload", [b"", b"\x00\x00" * 160])
def test_empty_or_silent_wav(registry, tmp_path, fake_load, payload):
    folder = tmp_path / "weights"
    folder.mkdir()
    registry.write_text(EXAMPLE.replace("/tmp/alpha", str(folder)))
    wav = tmp_path / "speech.wav"
    write_wav(wav, payload)
    code, body, _ = invoke(["transcribe", str(wav), "--json"])
    assert code == 1
    assert body["error"]["code"] == "audio_empty"
    assert fake_load == []


def test_no_active_model(registry, tmp_path):
    wav = tmp_path / "speech.wav"
    write_wav(wav, b"\x01\x00")
    code, body, _ = invoke(["transcribe", str(wav), "--json"])
    assert code == 1
    assert body["error"]["code"] == "no_active_model"


def test_unknown_model_flag(registry):
    registry.write_text(EXAMPLE)
    code, body, _ = invoke(["models", "use", "nope", "--json"])
    assert code == 1
    assert body["error"]["code"] == "unknown_model"


def test_check_without_files(registry, tmp_path):
    folder = tmp_path / "weights"
    folder.mkdir()
    registry.write_text(EXAMPLE.replace("/tmp/alpha", str(folder)))
    code, body, _ = invoke(["models", "check", "--json"])
    assert code == 1
    assert body["ok"] is False
    assert body["error"]["code"] == "model_dir_missing"


def test_example_file_has_no_models():
    example = Path(__file__).resolve().parents[1] / "models.example.toml"
    import tomlkit

    document = tomlkit.parse(example.read_text(encoding="utf-8"))
    assert document["active"] == ""
    assert "models" not in document
