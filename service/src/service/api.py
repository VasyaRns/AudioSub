"""HTTP API индекса и моделей. Контракт — service/API.md."""

import asyncio
import hmac
import json
import threading

from fastapi import FastAPI, Query
from fastapi.responses import JSONResponse, Response, StreamingResponse
from starlette.exceptions import HTTPException as StarletteHTTPException
from starlette.requests import Request

from service.debug import sample_threads
from service.freshness import snapshot as freshness_snapshot
from service.errors import ServiceError
from service.hub import Hub, check_updates
from service.index import Journal, parse_day
from service.registry import delete_model, list_models, save_model, slug_id, use_model
from service.settings import defaults


def create_app(
    journal: Journal,
    token: str | None,
    *,
    offline: bool = False,
    hub: Hub | None = None,
    settings=None,
    debug: bool = False,
) -> FastAPI:
    hub = hub or Hub(offline=offline)
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)

    @app.middleware("http")
    async def authorize(request: Request, call_next):
        if token and not _authorized(request.headers.get("authorization", ""), token):
            return _error(401, "unauthorized", "Неверный токен")
        return await call_next(request)

    @app.exception_handler(ServiceError)
    async def service_error(_: Request, error: ServiceError):
        status = 404 if error.code == "not_found" else 400
        return _error(status, error.code, error.message)

    @app.exception_handler(StarletteHTTPException)
    async def http_error(_: Request, error: StarletteHTTPException):
        if error.status_code == 404:
            return _error(404, "not_found", "Нет такого адреса")
        return _error(error.status_code, "http_error", str(error.detail))

    @app.get("/health")
    def health() -> dict:
        return journal.health()

    @app.get("/sessions")
    def sessions(
        since: str | None = Query(None, alias="from"),
        until: str | None = Query(None, alias="to"),
    ) -> list:
        return journal.sessions(_day(since), _day(until))

    @app.get("/sessions/{session_id}/raw")
    def raw(session_id: str) -> Response:
        return Response(journal.raw(session_id), media_type=journal.raw_media_type(session_id))

    @app.get("/settings")
    def read_settings() -> dict:
        if settings is None:
            return defaults()
        return settings.load()

    @app.put("/settings")
    async def write_settings(request: Request) -> dict:
        if settings is None:
            raise ServiceError("invalid_settings", "Настройки недоступны")
        saved = settings.update(await _object(request))
        journal.adopt(saved)
        journal.open()
        return saved

    @app.get("/sessions/{session_id}")
    def session(session_id: str) -> dict:
        return journal.session(session_id)

    @app.get("/search")
    def search(q: str = "") -> list:
        return journal.search(q)

    @app.get("/stats")
    def stats(days: str = "7") -> dict:
        try:
            count = int(days)
        except ValueError:
            raise ServiceError("invalid_days", f"days должен быть целым числом: {days}") from None
        return journal.stats(count)

    @app.get("/models")
    def models() -> dict:
        payload = list_models()
        return {"active": payload["active"], "models": payload["models"]}

    @app.post("/models/inspect")
    async def inspect(request: Request) -> dict:
        body = await _object(request)
        url = body.get("url")
        if not isinstance(url, str) or not url.strip():
            raise ServiceError("invalid_url", "Укажите ссылку на huggingface.co/владелец/репозиторий")
        return hub.inspect(url, token=_token_override(body)).payload()

    @app.post("/models/download")
    async def download(request: Request) -> StreamingResponse:
        body = await _object(request)
        url = body.get("url")
        if not isinstance(url, str) or not url.strip():
            raise ServiceError("invalid_url", "Укажите ссылку на huggingface.co/владелец/репозиторий")
        revision = body.get("revision")
        if revision is not None and not isinstance(revision, str):
            raise ServiceError("invalid_url", "Поле revision должно быть строкой")
        token = _token_override(body)
        inspection = hub.inspect(url, revision or None, token)
        if not inspection.supported:
            raise ServiceError("unsupported_format", inspection.message)
        return StreamingResponse(
            _download_events(request, hub, inspection, token),
            media_type="text/event-stream",
            headers={"Cache-Control": "no-cache"},
        )

    @app.post("/models/use")
    async def use(request: Request) -> dict:
        body = await _object(request)
        model_id = body.get("id")
        if not isinstance(model_id, str) or not model_id:
            raise ServiceError("unknown_model", "Укажите id модели")
        return {"active": use_model(model_id)["active"]}

    @app.delete("/models/{model_id}")
    def remove(model_id: str) -> dict:
        return delete_model(model_id)

    @app.post("/models/check-updates")
    async def updates(request: Request) -> dict:
        body = await _optional_object(request)
        return check_updates(hub, _token_override(body))

    if debug:

        @app.get("/debug/threads")
        async def debug_threads() -> dict:
            return await sample_threads()

        @app.get("/debug/freshness")
        def debug_freshness() -> dict:
            return freshness_snapshot()

    return app


async def _download_events(request: Request, hub: Hub, inspection, token: str | None):
    loop = asyncio.get_running_loop()
    queue: asyncio.Queue = asyncio.Queue()
    cancel = threading.Event()

    def run() -> None:
        try:
            destination = hub.download(
                inspection,
                cancel=cancel,
                token=token,
                on_progress=lambda received, total, name: loop.call_soon_threadsafe(
                    queue.put_nowait,
                    {"event": "progress", "received": received, "total": total, "file": name},
                ),
            )
            saved = save_model(
                path=str(destination),
                model=inspection.model,
                model_id=slug_id(inspection.repo.split("/", 1)[1]),
                quantization=inspection.quantization,
                name=inspection.name,
                language=inspection.language or "ru",
                source="huggingface",
                revision=inspection.revision,
                ref=inspection.ref,
                repo=inspection.repo,
                url=inspection.url,
                license_name=inspection.license,
                noncommercial=inspection.noncommercial,
                load=True,
                activate=False,
                overwrite=True,
            )
            loop.call_soon_threadsafe(
                queue.put_nowait,
                {"event": "done", "id": saved["id"], "path": str(destination), "name": inspection.name},
            )
        except ServiceError as error:
            loop.call_soon_threadsafe(
                queue.put_nowait, {"event": "error", "code": error.code, "message": error.message}
            )
        except Exception as error:
            loop.call_soon_threadsafe(
                queue.put_nowait, {"event": "error", "code": "hub_failed", "message": f"{type(error).__name__}: {error}"}
            )
        finally:
            loop.call_soon_threadsafe(queue.put_nowait, None)

    worker = asyncio.create_task(asyncio.to_thread(run))
    try:
        while True:
            if await request.is_disconnected():
                cancel.set()
            try:
                item = await asyncio.wait_for(queue.get(), timeout=0.2)
            except TimeoutError:
                continue
            if item is None:
                break
            yield f"data: {json.dumps(item, ensure_ascii=False)}\n\n"
    finally:
        cancel.set()
        await worker


def _token_override(body: dict) -> str | None:
    if "token" not in body:
        return None
    raw = body["token"]
    if not isinstance(raw, str):
        raise ServiceError("invalid_url", "Поле token должно быть строкой")
    return raw


async def _optional_object(request: Request) -> dict:
    raw = await request.body()
    if not raw.strip():
        return {}
    try:
        body = json.loads(raw)
    except json.JSONDecodeError as error:
        raise ServiceError("invalid_url", "Нужен JSON") from error
    if not isinstance(body, dict):
        raise ServiceError("invalid_url", "Нужен JSON-объект")
    return body


async def _object(request: Request) -> dict:
    try:
        body = await request.json()
    except Exception as error:
        raise ServiceError("invalid_url", "Нужен JSON") from error
    if not isinstance(body, dict):
        raise ServiceError("invalid_url", "Нужен JSON-объект")
    return body


def _day(value: str | None):
    if value is None or value == "":
        return None
    return parse_day(value)


def _authorized(header: str, token: str) -> bool:
    expected = f"Bearer {token}".encode()
    given = header.encode()
    if len(given) != len(expected):
        return False
    return hmac.compare_digest(given, expected)


def _error(status: int, code: str, message: str) -> JSONResponse:
    return JSONResponse({"ok": False, "error": {"code": code, "message": message}}, status_code=status)
