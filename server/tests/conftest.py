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


APP_ROLE = "clearing_app_test"


@pytest.fixture(scope="session")
def owner_engine(database_url):
    engine = create_engine(database_url)
    yield engine
    engine.dispose()


@pytest.fixture(scope="session")
def app_database_url(database_url, owner_engine):
    """Приложение в тестах работает под учетной записью с минимальными правами, как в docker compose."""
    from sqlalchemy.engine import make_url

    from app.cli import grant_app_role

    with owner_engine.begin() as conn:
        if not conn.execute(text("SELECT 1 FROM pg_roles WHERE rolname = :r"), {"r": APP_ROLE}).scalar():
            conn.execute(text(f"CREATE ROLE {APP_ROLE} LOGIN"))
        grant_app_role(conn, APP_ROLE)
    return make_url(database_url).set(username=APP_ROLE, password=None).render_as_string(hide_password=False)


@pytest.fixture(scope="session")
def settings(app_database_url, node_key):
    from app.config import Settings

    return Settings(database_url=app_database_url, node_key=node_key, jwt_secret=b"test-jwt-secret-0123456789abcdef-xyz", cookie_secure=True)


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
    owner_engine = request.getfixturevalue("owner_engine")
    from app.db.models import Base

    tables = [t.name for t in Base.metadata.sorted_tables]
    if tables:
        with owner_engine.begin() as conn:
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


# --- Часы и администратор --------------------------------------------------

T0 = 1_796_000_000  # 2026-11-29: фиксированное «сейчас» тестов узла


class FakeClock:
    def __init__(self, now: int):
        self.now = now

    def advance(self, seconds: int) -> None:
        self.now += seconds


@pytest.fixture
def clock(monkeypatch):
    from app import clock as clock_module

    fake = FakeClock(T0)
    monkeypatch.setattr(clock_module, "now_ts", lambda: fake.now)
    return fake


ADMIN_LOGIN = "admin"
ADMIN_PASSWORD = "correct horse battery"


@pytest.fixture
def admin(app, database_url):
    from app.services import admins

    with app.state.session_factory() as session:
        return admins.create_admin(session, ADMIN_LOGIN, ADMIN_PASSWORD)


def login_csrf(client) -> str:
    import re

    page = client.get("/admin/login")
    return re.search(r'name="csrf_token" value="([0-9a-f]+)"', page.text).group(1)


def do_login(client, login=ADMIN_LOGIN, password=ADMIN_PASSWORD):
    return client.post(
        "/admin/login",
        data={"login": login, "password": password, "csrf_token": login_csrf(client)},
        follow_redirects=False,
    )


def page_csrf(client, url: str = "/admin/participants") -> str:
    import re

    page = client.get(url)
    return re.search(r'name="csrf_token" value="([0-9a-f]+)"', page.text).group(1)


@pytest.fixture
def admin_client(client, admin, clock):
    response = do_login(client)
    assert response.status_code == 303, response.text
    return client
