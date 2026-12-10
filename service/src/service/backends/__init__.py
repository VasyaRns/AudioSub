from service.backends.onnx_asr import OnnxAsrBackend

BACKENDS: dict[str, "Backend"] = {}


class Backend:
    name = ""

    def load(self, entry: "ModelEntry") -> None:
        raise NotImplementedError

    def transcribe_file(self, entry: "ModelEntry", wav):
        raise NotImplementedError

    def recognizer(self, entry: "ModelEntry"):
        raise NotImplementedError

    def stream_recognizers(self, entry: "ModelEntry"):
        raise NotImplementedError


def register(backend: Backend) -> Backend:
    BACKENDS[backend.name] = backend
    return backend


register(OnnxAsrBackend())
