"""Общее для замеров: подготовка пустой базы и приложения.

Замеры удаляют все данные в указанной базе, поэтому адрес базы передается
явно через BENCH_DATABASE_URL, и это не должна быть рабочая база узла.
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
    start = time.perf_counter()
    yield
    results[name] = time.perf_counter() - start
