"""Приложение FastAPI: REST API для клиентов и веб-интерфейс администратора."""

from __future__ import annotations

from pathlib import Path

from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, PlainTextResponse, RedirectResponse
from fastapi.staticfiles import StaticFiles

from .admin.routes import router as admin_router
from .admin.security import CsrfError, NotAuthenticated
from .api.routes import router as api_router
from .config import Settings, load_settings
from .db.session import make_engine, make_session_factory
from .services.errors import ServiceError

SECURITY_HEADERS = {
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Content-Security-Policy": "default-src 'self'; frame-ancestors 'none'; form-action 'self'",
}


def create_app(settings: Settings | None = None) -> FastAPI:
    """Создает приложение. Если настройки не переданы, читает их из окружения."""
    settings = settings or load_settings()
    app = FastAPI(title="Узел автономных взаиморасчетов", docs_url=None, redoc_url=None, openapi_url=None)
    app.state.settings = settings
    app.state.engine = make_engine(settings.database_url)
    app.state.session_factory = make_session_factory(app.state.engine)

    app.include_router(api_router)
    app.include_router(admin_router)
    app.mount("/admin/static", StaticFiles(directory=Path(__file__).parent / "admin" / "static"), name="static")

    @app.middleware("http")
    async def security_headers(request: Request, call_next):
        response = await call_next(request)
        for name, value in SECURITY_HEADERS.items():
            response.headers.setdefault(name, value)
        return response

    @app.exception_handler(ServiceError)
    async def service_error(request: Request, exc: ServiceError):
        return JSONResponse({"code": exc.code, "message": exc.message, **exc.extra}, status_code=exc.status_code)

    @app.exception_handler(RequestValidationError)
    async def validation_error(request: Request, exc: RequestValidationError):
        first = exc.errors()[0] if exc.errors() else {}
        field = ".".join(str(p) for p in first.get("loc", [])[1:])
        return JSONResponse(
            {"code": "invalid_request", "message": f"Неверный формат запроса: {field or 'тело'}"}, status_code=422
        )

    @app.exception_handler(NotAuthenticated)
    async def not_authenticated(request: Request, exc: NotAuthenticated):
        return RedirectResponse("/admin/login", status_code=303)

    @app.exception_handler(CsrfError)
    async def csrf_error(request: Request, exc: CsrfError):
        return PlainTextResponse("Форма устарела или подделана (неверный токен CSRF). Обновите страницу.", status_code=403)

    return app


def app_factory() -> FastAPI:
    """Создает приложение для запуска командой uvicorn --factory app.main:app_factory."""
    return create_app()
