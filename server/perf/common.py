"""Подготовка базы и приложения для замеров.

Замеры удаляют все данные в базе, поэтому ее адрес нужно явно указать в BENCH_DATABASE_URL.
Рабочую базу узла использовать нельзя.
"""

from __future__ import annotations

import os
import sys
import time
from contextlib import contextmanager
from pathlib import Path

from sqlalchemy import create_engine, text

SERVER_DIR = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(SERVER_DIR), str(SERVER_DIR.parent)]


def bench_url() -> str:
    url = os.environ.get("BENCH_DATABASE_URL")
    if not url:
        sys.exit("Укажите BENCH_DATABASE_URL — пустую базу для замеров (все данные в ней будут удалены)")
    return url


def fresh_database(url: str) -> None:
    """Удаляет все данные и создает схему заново."""
    from alembic import command
    from alembic.config import Config

    engine = create_engine(url)
    with engine.begin() as conn:
        conn.execute(text("DROP SCHEMA public CASCADE"))
        conn.execute(text("CREATE SCHEMA public"))
    engine.dispose()
    cfg = Config(str(SERVER_DIR / "alembic.ini"))
    cfg.attributes["database_url"] = url
    command.upgrade(cfg, "head")


@contextmanager
def timer(results: dict, name: str):
    """Измеряет время выполнения блока и сохраняет его в results."""
    start = time.perf_counter()
    yield
    results[name] = time.perf_counter() - start
