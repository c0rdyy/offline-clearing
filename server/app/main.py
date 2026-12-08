"""Точка входа узла: FastAPI-приложение с REST API и веб-интерфейсом администратора."""

from __future__ import annotations

from fastapi import FastAPI

from .api.routes import router as api_router
from .config import Settings, load_settings
from .db.session import make_engine, make_session_factory


def create_app(settings: Settings | None = None) -> FastAPI:
    settings = settings or load_settings()
    app = FastAPI(title="Узел автономных взаиморасчетов", docs_url=None, redoc_url=None, openapi_url=None)
    app.state.settings = settings
    app.state.engine = make_engine(settings.database_url)
    app.state.session_factory = make_session_factory(app.state.engine)
    app.include_router(api_router)
    return app


def app_factory() -> FastAPI:
    """Для запуска: uvicorn --factory app.main:app_factory."""
    return create_app()
