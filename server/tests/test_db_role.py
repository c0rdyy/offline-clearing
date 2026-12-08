"""B10: у учетной записи приложения минимальные права (06, п. 3.6; У13, У15)."""

import pytest
from sqlalchemy import create_engine, text
from sqlalchemy.engine import make_url
from sqlalchemy.exc import ProgrammingError

from app.cli import grant_app_role

ROLE = "clearing_app_test"


@pytest.fixture
def app_engine(owner_engine, database_url):
    with owner_engine.begin() as conn:
        exists = conn.execute(text("SELECT 1 FROM pg_roles WHERE rolname = :r"), {"r": ROLE}).scalar()
        if not exists:
            conn.execute(text(f"CREATE ROLE {ROLE} LOGIN"))
        grant_app_role(conn, ROLE)
    url = make_url(database_url).set(username=ROLE, password=None)
    engine = create_engine(url)
    yield engine
    engine.dispose()


def run(engine, sql):
    with engine.begin() as conn:
        return conn.execute(text(sql))


def test_app_role_can_read_and_write(app_engine):
    run(app_engine, "INSERT INTO settings (key, value) VALUES ('x', '1')")
    run(app_engine, "UPDATE settings SET value = '2' WHERE key = 'x'")
    run(app_engine, "INSERT INTO admin_audit_log (action, details) VALUES ('test', '{}')")
    assert run(app_engine, "SELECT count(*) FROM admin_audit_log").scalar() == 1


@pytest.mark.parametrize("sql", [
    "DELETE FROM settings",
    "UPDATE admin_audit_log SET action = 'forged'",
    "UPDATE ledger_entries SET amount = 1",
    "TRUNCATE transactions",
    "DROP TABLE transactions",
    "CREATE TABLE hack (id int)",
    "UPDATE alembic_version SET version_num = 'x'",
])
def test_app_role_restrictions(app_engine, sql):
    with pytest.raises(ProgrammingError):
        run(app_engine, sql)
