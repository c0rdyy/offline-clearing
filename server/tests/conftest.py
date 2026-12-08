"""Общие данные тестов узла.

Тестам нужна пустая база PostgreSQL. Адрес задается переменной
TEST_DATABASE_URL, например postgresql+psycopg://postgres@localhost/clearing_test.
Без нее тесты узла пропускаются, а тесты протокола выполняются как обычно.
"""

from __future__ import annotations

import os
from pathlib import Path

import pytest

pytest.importorskip("fastapi")
pytest.importorskip("sqlalchemy")

from alembic import command  # noqa: E402
from alembic.config import Config  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402
from sqlalchemy import create_engine, text  # noqa: E402

from protocol import crypto  # noqa: E402

SERVER_DIR = Path(__file__).resolve().parent.parent
TEST_DATABASE_URL = os.environ.get("TEST_DATABASE_URL")


def run_migrations(url: str, revision: str = "head") -> None:
    cfg = Config(str(SERVER_DIR / "alembic.ini"))
    cfg.attributes["database_url"] = url
    command.upgrade(cfg, revision)


@pytest.fixture(scope="session")
def database_url() -> str:
    if not TEST_DATABASE_URL:
        pytest.skip("TEST_DATABASE_URL не задан: тесты узла пропущены")
    engine = create_engine(TEST_DATABASE_URL)
    with engine.begin() as conn:
        conn.execute(text("DROP SCHEMA public CASCADE"))
        conn.execute(text("CREATE SCHEMA public"))
    engine.dispose()
    run_migrations(TEST_DATABASE_URL)
    return TEST_DATABASE_URL


@pytest.fixture(scope="session")
def node_key():
    return crypto.private_key_from_int(0x5EED_0001)


@pytest.fixture(scope="session")
def settings(database_url, node_key):
    from app.config import Settings

    return Settings(database_url=database_url, node_key=node_key, jwt_secret=b"test-jwt-secret", cookie_secure=True)


@pytest.fixture(scope="session")
def app(settings):
    from app.main import create_app

    return create_app(settings)


@pytest.fixture(autouse=True)
def _clean_db(request):
    """Очистить таблицы перед каждым тестом узла."""
    if "database_url" not in request.fixturenames:
        yield
        return
    app = request.getfixturevalue("app")
    from app.db.models import Base

    tables = [t.name for t in Base.metadata.sorted_tables]
    if tables:
        with app.state.engine.begin() as conn:
            conn.execute(text(f"TRUNCATE {', '.join(tables)} RESTART IDENTITY CASCADE"))
            _after_truncate(conn)
    yield


def _after_truncate(conn) -> None:
    """Вернуть данные, которые создает миграция (счет оператора, настройки)."""
    from app.db import seed_reference

    seed_reference.restore(conn)


@pytest.fixture
def client(app, database_url):
    with TestClient(app, base_url="https://testserver") as c:
        yield c


@pytest.fixture
def db(app, database_url):
    with app.state.session_factory() as session:
        yield session
