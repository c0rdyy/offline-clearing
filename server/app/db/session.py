"""Подключение к PostgreSQL через SQLAlchemy 2 (psycopg 3)."""

from __future__ import annotations

from collections.abc import Iterator

from fastapi import Request
from sqlalchemy import create_engine
from sqlalchemy.engine import Engine
from sqlalchemy.orm import Session, sessionmaker


def make_engine(url: str, **kwargs) -> Engine:
    return create_engine(url, pool_pre_ping=True, **kwargs)


def make_session_factory(engine: Engine) -> sessionmaker[Session]:
    # expire_on_commit=False: объекты остаются читаемыми после фиксации транзакции.
    return sessionmaker(engine, expire_on_commit=False)


def get_db(request: Request) -> Iterator[Session]:
    """Сессия на запрос. Сервисы сами открывают транзакцию через session.begin()."""
    with request.app.state.session_factory() as session:
        yield session
