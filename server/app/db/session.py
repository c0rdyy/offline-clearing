"""Подключение к PostgreSQL."""

from __future__ import annotations

from collections.abc import Iterator

from fastapi import Request
from sqlalchemy import create_engine
from sqlalchemy.engine import Engine
from sqlalchemy.orm import Session, sessionmaker


def make_engine(url: str, **kwargs) -> Engine:
    return create_engine(url, pool_pre_ping=True, **kwargs)


def make_session_factory(engine: Engine) -> sessionmaker[Session]:
    # Иначе после фиксации транзакции каждое обращение к объекту вызывало бы новый запрос.
    return sessionmaker(engine, expire_on_commit=False)


def get_db(request: Request) -> Iterator[Session]:
    """Открывает сессию на время запроса. Транзакции начинают сами сервисы."""
    with request.app.state.session_factory() as session:
        yield session
