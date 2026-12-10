import hashlib
import json
import threading
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from service.api import create_app
from service.hub import Hub, parse_url
from service.index import Journal
from service.main import main

URL = "https://huggingface.co/istupakov/gigaam-v3-onnx"
V4 = "https://huggingface.co/ai-sage/GigaAM-v4"
SHA = "a" * 40


class FakeBody:
    def __init__(self, status: int, data: bytes):
        self.status = status
        self.headers = {}
        self.data = data
        self._pos = 0

    def read(self, size: int) -> bytes:
        chunk = self.data[self._pos : self._pos + size]
        self._pos += len(chunk)
        return chunk

    def close(self) -> None:
        pass


class HubFake:
    def __init__(self, payload: dict, blobs: dict[str, bytes] | None = None, status: int = 200):
        self.payload = payload
        self.blobs = blobs or {}
        self.calls: list[tuple[str, dict]] = []
        self.status = status

    def opener(self, url: str, headers: dict):
        self.calls.append((url, dict(headers)))
        if "/api/models/" in url:
            return FakeBody(self.status, json.dumps(self.payload).encode())
        name = url.split("/resolve/", 1)[1].split("/", 1)[1]
        data = self.blobs[name]
        if headers.get("Range", "").startswith("bytes="):
            start = int(headers["Range"].removeprefix("bytes=").split("-", 1)[0])
            return FakeBody(206, data[start:])
        return FakeBody(200, data)


def card(siblings: list[dict], *, license_name: str = "mit", language=None, sha: str = SHA) -> dict:
    return {
        "sha": sha,
        "cardData": {"license": license_name, "language": language or ["ru"]},
        "siblings": siblings,
    }


def sibling(name: str, data: bytes, sha: str | None = None) -> dict:
    item = {"rfilename": name, "size": len(data)}
    if sha:
        item["lfs"] = {"sha256": sha, "size": len(data)}
    return item


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def gigaam_blobs() -> dict[str, bytes]:
    return {
        "v3_e2e_ctc.onnx": b"fp32-weights",
        "v3_e2e_ctc.int8.onnx": b"int8-weights",
        "v3_e2e_ctc_vocab.txt": b"vocab",
        "config.json": b"{}",
        "v3_e2e_rnnt_encoder.int8.onnx": b"encoder",
        "train.py": b"print(1)",
        "weights.bin": b"pickle",
    }


def gigaam_card() -> dict:
    blobs = gigaam_blobs()
    siblings = []
    for name, data in blobs.items():
        sha = digest(data) if name.endswith(".onnx") else None
        siblings.append(sibling(name, data, sha))
    return card(siblings, language=["ru", "en"])


def v4_card() -> dict:
    names = {
        "config.json": b"{}",
        "e2e_tokenizer.model": b"spm",
        "model.safetensors": b"safe",
        "modeling_gigaam.py": b"code",
        "raw_tokenizer.model": b"raw",
    }
    return card([sibling(name, data) for name, data in names.items()], license_name="mit")


@pytest.fixture
def registry(tmp_path, monkeypatch):
    path = tmp_path / "models.toml"
    monkeypatch.setenv("AUDIOSUB_MODELS", str(path))
    monkeypatch.setattr("service.hub.disk_free", lambda folder: 10**12)
    return path


@pytest.fixture
def fake_load(monkeypatch):
    import onnx_asr

    calls = []

    def load(model, path, quantization=None, providers=None, **kwargs):
        calls.append({"model": model, "quantization": quantization, "path": Path(path)})
        return object()

    monkeypatch.setattr(onnx_asr, "load_model", load)
    return calls


def client_for(tmp_path: Path, hub: Hub) -> TestClient:
    journal = Journal(tmp_path / "sub", tmp_path / "index.db", None)
    return TestClient(create_app(journal, None, hub=hub))


def events(response) -> list[dict]:
    found = []
    for line in response.read().decode().splitlines():
        if line.startswith("data: "):
            found.append(json.loads(line.removeprefix("data: ")))
    return found


def test_parse_url_accepts_tree_revision():
    assert parse_url("https://huggingface.co/ai-sage/GigaAM-v4") == ("ai-sage/GigaAM-v4", "")
    assert parse_url("huggingface.co/ai-sage/GigaAM-v4/") == ("ai-sage/GigaAM-v4", "")
    assert parse_url("https://huggingface.co/ai-sage/GigaAM-v4/tree/main") == ("ai-sage/GigaAM-v4", "main")
    assert parse_url("https://huggingface.co/ai-sage/GigaAM-v4/tree/ctc") == ("ai-sage/GigaAM-v4", "ctc")
    assert parse_url("https://huggingface.co/ai-sage/GigaAM-v4?not-for-all-audiences=true") == (
        "ai-sage/GigaAM-v4",
        "",
    )
    assert parse_url("https://huggingface.co/ai-sage/GigaAM-v4\nскопировано с страницы") == (
        "ai-sage/GigaAM-v4",
        "",
    )
    assert parse_url("`https://huggingface.co/ai-sage/GigaAM-v4`") == ("ai-sage/GigaAM-v4", "")
    assert parse_url("https://huggingface.co/ai-sage/GigaAM-v4\u200b") == ("ai-sage/GigaAM-v4", "")
    assert parse_url("https://huggingface.co/ai-sage/GigaAM-v4/blob/main/README.md") == (
        "ai-sage/GigaAM-v4",
        "",
    )
    with pytest.raises(Exception) as error:
        parse_url("https://github.com/ai-sage/GigaAM-v4")
    assert error.value.code == "invalid_url"
    with pytest.raises(Exception):
        parse_url("https://huggingface.co/datasets/ai-sage/GigaAM-v4")


def test_gigaam_v4_weights_redirect_and_download_nothing(tmp_path, registry):
    fake = HubFake(v4_card())
    hub = Hub(opener=fake.opener, token_reader=lambda: None)
    inspected = hub.inspect(V4 + "/tree/ctc")
    assert inspected.repo == "istupakov/gigaam-v4-onnx"
    assert inspected.supported is False
    assert "istupakov/gigaam-v4-onnx" in inspected.message
    assert ".py" in inspected.message
    assert inspected.license == "mit"
    assert inspected.noncommercial is False
    assert fake.calls[0][0] == "https://huggingface.co/api/models/istupakov/gigaam-v4-onnx?blobs=true"
    with client_for(tmp_path, hub) as client:
        response = client.post("/models/download", json={"url": V4, "revision": "ctc"})
    assert response.status_code == 400
    assert response.json()["error"]["code"] == "unsupported_format"
    assert not any("/resolve/" in url for url, _ in fake.calls)
    assert not any("/revision/ctc" in url for url, _ in fake.calls)
    assert not registry.exists()


def v4_onnx_blobs() -> dict[str, bytes]:
    return {
        "v4_ctc.onnx": b"fp32-weights",
        "v4_ctc.int8.onnx": b"int8-weights",
        "v4_ctc_vocab.txt": b"raw-vocab",
        "v4_ctc_e2e_vocab.txt": b"e2e-vocab",
        "v4_rnnt_encoder.int8.onnx": b"encoder",
        "v4_rnnt_decoder.int8.onnx": b"decoder",
        "v4_rnnt_joint.int8.onnx": b"joint",
        "v4_rnnt_e2e_decoder.int8.onnx": b"e2e-decoder",
        "v4_rnnt_e2e_joint.int8.onnx": b"e2e-joint",
        "v4_rnnt_vocab.txt": b"rnnt-vocab",
        "v4_rnnt_e2e_vocab.txt": b"rnnt-e2e-vocab",
        "config.json": b'{"version":"v4"}',
        "modeling_gigaam.py": b"code",
        "weights.bin": b"pickle",
    }


def v4_onnx_card() -> dict:
    blobs = v4_onnx_blobs()
    siblings = []
    for name, data in blobs.items():
        sha = digest(data) if name.endswith(".onnx") else None
        siblings.append(sibling(name, data, sha))
    return card(siblings, language=["ru", "en"])


def test_gigaam_v4_onnx_repo_picks_int8_e2e_ctc(tmp_path, registry, fake_load):
    blobs = v4_onnx_blobs()
    fake = HubFake(v4_onnx_card(), blobs)
    hub = Hub(opener=fake.opener, token_reader=lambda: None)
    inspected = hub.inspect("https://huggingface.co/ai-sage/GigaAM-v4")
    assert inspected.supported is True
    assert inspected.repo == "istupakov/gigaam-v4-onnx"
    assert inspected.model == "gigaam-v4-e2e-ctc"
    assert inspected.quantization == "int8"
    assert [item.name for item in inspected.download] == [
        "v4_ctc.int8.onnx",
        "v4_ctc_e2e_vocab.txt",
        "config.json",
    ]
    with client_for(tmp_path, hub) as client:
        with client.stream("POST", "/models/download", json={"url": V4}) as response:
            assert response.status_code == 200
            body = events(response)
    assert body[-1]["event"] == "done"
    assert body[-1]["id"] == "gigaam-v4-onnx"
    assert body[-1]["name"] == "GigaAM v4 · e2e CTC"
    folder = Path(body[-1]["path"])
    assert (folder / "v4_ctc.int8.onnx").read_bytes() == blobs["v4_ctc.int8.onnx"]
    assert not (folder / "modeling_gigaam.py").exists()
    assert not (folder / "weights.bin").exists()
    assert not (folder / "v4_ctc.onnx").exists()
    assert not (folder / "v4_rnnt_encoder.int8.onnx").exists()
    assert fake_load[0]["model"] == "gigaam-v4-e2e-ctc"
    assert fake_load[0]["quantization"] == "int8"
    resolved = [url for url, _ in fake.calls if "/resolve/" in url]
    assert resolved == [
        f"https://huggingface.co/istupakov/gigaam-v4-onnx/resolve/{SHA}/v4_ctc.int8.onnx",
        f"https://huggingface.co/istupakov/gigaam-v4-onnx/resolve/{SHA}/v4_ctc_e2e_vocab.txt",
        f"https://huggingface.co/istupakov/gigaam-v4-onnx/resolve/{SHA}/config.json",
    ]


def test_gigaam_v4_rnnt_matches_when_ctc_files_are_absent(registry):
    names = [
        "v4_rnnt_encoder.int8.onnx",
        "v4_rnnt_decoder.int8.onnx",
        "v4_rnnt_e2e_decoder.int8.onnx",
        "v4_rnnt_joint.int8.onnx",
        "v4_rnnt_e2e_joint.int8.onnx",
        "v4_rnnt_vocab.txt",
        "config.json",
    ]
    payload = card([sibling(name, b"x") for name in names])
    inspected = Hub(opener=HubFake(payload).opener, token_reader=lambda: None).inspect(
        "https://huggingface.co/istupakov/gigaam-v4-onnx"
    )
    assert inspected.supported is True
    assert inspected.model == "gigaam-v4-rnnt"
    assert [item.name for item in inspected.download] == [
        "v4_rnnt_encoder.int8.onnx",
        "v4_rnnt_decoder.int8.onnx",
        "v4_rnnt_joint.int8.onnx",
        "v4_rnnt_vocab.txt",
        "config.json",
    ]


def test_noncommercial_license_flag(registry):
    fake = HubFake(card([sibling("readme.md", b"x")], license_name="cc-by-nc-sa"))
    inspected = Hub(opener=fake.opener, token_reader=lambda: None).inspect(V4)
    assert inspected.noncommercial is True
    assert inspected.supported is False


def test_inspect_picks_int8_ctc_and_skips_code(tmp_path, registry):
    fake = HubFake(gigaam_card())
    hub = Hub(opener=fake.opener, token_reader=lambda: "hf_test")
    with client_for(tmp_path, hub) as client:
        body = client.post("/models/inspect", json={"url": URL + "/tree/main"}).json()
    assert body["supported"] is True
    assert body["format"] == "GigaAM CTC (INT8)"
    assert body["message"] == "Формат поддерживается: GigaAM CTC (INT8)"
    assert body["quantization"] == "int8"
    assert body["language"] == "ru+en"
    names = [item["name"] for item in body["files"]]
    assert names == ["v3_e2e_ctc.int8.onnx", "v3_e2e_ctc_vocab.txt", "config.json"]
    assert "train.py" not in names
    assert "weights.bin" not in names
    assert fake.calls[0][0].endswith("/revision/main?blobs=true")
    assert fake.calls[0][1]["Authorization"] == "Bearer hf_test"


def test_download_progress_sha_and_registry(tmp_path, registry, fake_load):
    blobs = gigaam_blobs()
    fake = HubFake(gigaam_card(), blobs)
    hub = Hub(opener=fake.opener, token_reader=lambda: None)
    with client_for(tmp_path, hub) as client:
        with client.stream("POST", "/models/download", json={"url": URL, "revision": SHA}) as response:
            assert response.status_code == 200
            body = events(response)
    assert body[0]["event"] == "progress"
    assert body[-1]["event"] == "done"
    assert body[-1]["id"] == "gigaam-v3-onnx"
    progress = [item for item in body if item["event"] == "progress"]
    assert progress[-1]["received"] == progress[-1]["total"]
    assert progress[-1]["total"] == sum(len(blobs[name]) for name in (
        "v3_e2e_ctc.int8.onnx",
        "v3_e2e_ctc_vocab.txt",
        "config.json",
    ))
    folder = Path(body[-1]["path"])
    assert (folder / "v3_e2e_ctc.int8.onnx").read_bytes() == blobs["v3_e2e_ctc.int8.onnx"]
    assert not (folder / "train.py").exists()
    assert not (folder / "weights.bin").exists()
    assert not (folder / "v3_e2e_ctc.onnx").exists()
    saved = registry.read_text()
    assert 'source = "huggingface"' in saved
    assert f'revision = "{SHA}"' in saved
    assert fake_load[0]["model"] == "gigaam-v3-e2e-ctc"
    assert fake_load[0]["quantization"] == "int8"
    resolved = [url for url, _ in fake.calls if "/resolve/" in url]
    assert resolved == [
        f"https://huggingface.co/istupakov/gigaam-v3-onnx/resolve/{SHA}/v3_e2e_ctc.int8.onnx",
        f"https://huggingface.co/istupakov/gigaam-v3-onnx/resolve/{SHA}/v3_e2e_ctc_vocab.txt",
        f"https://huggingface.co/istupakov/gigaam-v3-onnx/resolve/{SHA}/config.json",
    ]


def test_download_resumes_partial_file(tmp_path, registry, fake_load):
    blobs = gigaam_blobs()
    fake = HubFake(gigaam_card(), blobs)
    hub = Hub(opener=fake.opener, token_reader=lambda: None)
    inspection = hub.inspect(URL)
    destination = tmp_path / "models" / "gigaam-v3-onnx"
    destination.mkdir(parents=True)
    part = destination / "v3_e2e_ctc.int8.onnx.part"
    part.write_bytes(blobs["v3_e2e_ctc.int8.onnx"][:4])
    cancel = threading.Event()
    hub.download(inspection, cancel=cancel, on_progress=lambda *_: None)
    ranges = [headers.get("Range") for url, headers in fake.calls if url.endswith("v3_e2e_ctc.int8.onnx")]
    assert ranges == ["bytes=4-"]
    assert (destination / "v3_e2e_ctc.int8.onnx").read_bytes() == blobs["v3_e2e_ctc.int8.onnx"]
    assert not part.exists()


def test_bad_sha_does_not_keep_the_file(tmp_path, registry, fake_load):
    blobs = gigaam_blobs()
    payload = gigaam_card()
    for item in payload["siblings"]:
        if item["rfilename"] == "v3_e2e_ctc.int8.onnx":
            item["lfs"]["sha256"] = "b" * 64
    fake = HubFake(payload, blobs)
    hub = Hub(opener=fake.opener, token_reader=lambda: None)
    inspection = hub.inspect(URL)
    with pytest.raises(Exception) as error:
        hub.download(inspection, cancel=threading.Event(), on_progress=lambda *_: None)
    assert error.value.code == "checksum"
    assert not registry.exists()
    assert list((tmp_path / "models").rglob("*.onnx")) == []


def test_cancel_stops_before_the_next_chunk(tmp_path, registry):
    blobs = gigaam_blobs()
    fake = HubFake(gigaam_card(), blobs)
    hub = Hub(opener=fake.opener, token_reader=lambda: None)
    inspection = hub.inspect(URL)
    cancel = threading.Event()

    def progress(received, total, name):
        if received:
            cancel.set()

    with pytest.raises(Exception) as error:
        hub.download(inspection, cancel=cancel, on_progress=progress)
    assert error.value.code == "cancelled"
    assert not registry.exists()


def test_no_space_does_not_request_files(tmp_path, registry, monkeypatch):
    monkeypatch.setattr("service.hub.disk_free", lambda folder: 10)
    fake = HubFake(gigaam_card(), gigaam_blobs())
    hub = Hub(opener=fake.opener, token_reader=lambda: None)
    inspection = hub.inspect(URL)
    with pytest.raises(Exception) as error:
        hub.download(inspection, cancel=threading.Event(), on_progress=lambda *_: None)
    assert error.value.code == "no_space"
    assert not any("/resolve/" in url for url, _ in fake.calls)


def test_offline_blocks_inspect_download_and_updates(tmp_path, registry):
    def boom(url, headers):
        raise AssertionError(url)

    hub = Hub(offline=True, opener=boom, token_reader=lambda: None)
    with client_for(tmp_path, hub) as client:
        inspect = client.post("/models/inspect", json={"url": URL})
        download = client.post("/models/download", json={"url": URL})
        registry.write_text(
            "\n".join(
                [
                    'active = "gigaam-v3-onnx"',
                    "",
                    "[models.gigaam-v3-onnx]",
                    'kind = "offline"',
                    'language = "ru"',
                    'backend = "onnx-asr"',
                    'path = "/tmp/model"',
                    'source = "huggingface"',
                    'revision = "abc"',
                    'repo = "istupakov/gigaam-v3-onnx"',
                    "",
                    "[models.gigaam-v3-onnx.options]",
                    'model = "gigaam-v3-e2e-ctc"',
                    "",
                ]
            )
        )
        updates = client.post("/models/check-updates")
    assert inspect.status_code == 400 and inspect.json()["error"]["code"] == "offline"
    assert download.status_code == 400 and download.json()["error"]["code"] == "offline"
    assert updates.status_code == 400 and updates.json()["error"]["code"] == "offline"


def test_check_updates_compares_sha_and_does_not_download(tmp_path, registry, fake_load):
    registry.write_text(
        "\n".join(
            [
                'active = "gigaam-v3-onnx"',
                "",
                "[models.gigaam-v3-onnx]",
                'kind = "offline"',
                'language = "ru"',
                'backend = "onnx-asr"',
                'path = "/tmp/model"',
                'source = "huggingface"',
                'revision = "old"',
                'repo = "istupakov/gigaam-v3-onnx"',
                'ref = "main"',
                "",
                "[models.gigaam-v3-onnx.options]",
                'model = "gigaam-v3-e2e-ctc"',
                "",
            ]
        )
    )
    fake = HubFake(card([], sha="new"))
    hub = Hub(opener=fake.opener, token_reader=lambda: None)
    with client_for(tmp_path, hub) as client:
        body = client.post("/models/check-updates").json()
        listed = client.get("/models").json()
    assert body == {"models": [{"id": "gigaam-v3-onnx", "revision": "old", "remote": "new", "update": True}]}
    assert listed["models"][0]["update"] is True
    assert not any("/resolve/" in url for url, _ in fake.calls)
    assert 'revision = "old"' in registry.read_text()


def test_delete_removes_managed_files_and_keeps_a_manual_folder(tmp_path, registry, fake_load):
    managed = tmp_path / "models" / "managed"
    managed.mkdir(parents=True)
    (managed / "v3_e2e_ctc.int8.onnx").write_bytes(b"x")
    manual = tmp_path / "manual"
    manual.mkdir()
    (manual / "v3_e2e_ctc.int8.onnx").write_bytes(b"x")
    registry.write_text(
        "\n".join(
            [
                'active = "managed"',
                "",
                "[models.managed]",
                'kind = "offline"',
                'language = "ru"',
                'backend = "onnx-asr"',
                f'path = "{managed}"',
                "",
                "[models.managed.options]",
                'model = "gigaam-v3-e2e-ctc"',
                "",
                "[models.manual]",
                'kind = "offline"',
                'language = "ru"',
                'backend = "onnx-asr"',
                f'path = "{manual}"',
                "",
                "[models.manual.options]",
                'model = "gigaam-v3-e2e-ctc"',
                "",
            ]
        )
    )
    hub = Hub(opener=lambda url, headers: FakeBody(500, b""), token_reader=lambda: None)
    with client_for(tmp_path, hub) as client:
        removed = client.delete("/models/managed").json()
        kept = client.delete("/models/manual").json()
        use = client.post("/models/use", json={"id": "missing"})
    assert removed["files_removed"] is True
    assert not managed.exists()
    assert kept["files_removed"] is False
    assert manual.exists()
    assert use.status_code == 400


def test_import_folder_works_without_network(tmp_path, registry, fake_load):
    folder = tmp_path / "My Model"
    folder.mkdir()
    (folder / "v3_e2e_ctc.int8.onnx").write_bytes(b"x")
    (folder / "v3_e2e_ctc_vocab.txt").write_bytes(b"v")
    (folder / "config.json").write_bytes(b"{}")
    (folder / "train.py").write_bytes(b"no")
    code = main(["models", "import", "--path", str(folder), "--json"])
    assert code == 0
    saved = registry.read_text()
    assert "[models.my-model]" in saved
    assert 'model = "gigaam-v3-e2e-ctc"' in saved
    assert 'quantization = "int8"' in saved
    assert "huggingface" not in saved
    assert fake_load[0]["quantization"] == "int8"

    empty = tmp_path / "empty"
    empty.mkdir()
    (empty / "modeling.py").write_bytes(b"x")
    code = main(["models", "import", "--path", str(empty), "--json"])
    assert code == 1
    assert saved.count("[models.") == registry.read_text().count("[models.")
