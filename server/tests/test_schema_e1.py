"""E1: миграция 0002 — ключ синхронизации и сеансы по расписанию (docs/10, п. 6.1)."""

import uuid
from datetime import datetime, timezone

import pytest
from alembic import command
from alembic.config import Config
from sqlalchemy import create_engine, select, text
from sqlalchemy.exc import IntegrityError

from app.db import models as m
from conftest import APP_ROLE, SERVER_DIR, run_migrations

NOW = datetime(2026, 12, 16, tzinfo=timezone.utc)


def _key() -> bytes:
    return bytes([4]) + uuid.uuid4().bytes * 4


def _participant(db, sync_key=None):
    p = m.Participant(name="A", status=m.ParticipantStatus.active, public_key=_key(), sync_public_key=sync_key)
    db.add(p)
    db.flush()
    return p


# --- Ключ синхронизации -------------------------------------------------------

def test_sync_key_optional(db):
    p = _participant(db)
    assert p.sync_public_key is None


def test_sync_key_stored(db):
    key = _key()
    p = _participant(db, sync_key=key)
    db.expire(p)
    assert p.sync_public_key == key


def test_sync_key_size(db):
    db.add(m.Participant(name="X", status=m.ParticipantStatus.active, public_key=_key(), sync_public_key=bytes(64)))
    with pytest.raises(IntegrityError):
        db.flush()


def test_sync_key_unique(db):
    key = _key()
    _participant(db, sync_key=key)
    db.add(m.Participant(name="Y", status=m.ParticipantStatus.active, public_key=_key(), sync_public_key=key))
    with pytest.raises(IntegrityError):
        db.flush()


def test_sync_key_differs_from_payment_key(db):
    key = _key()
    db.add(m.Participant(name="X", status=m.ParticipantStatus.active, public_key=key, sync_public_key=key))
    with pytest.raises(IntegrityError):
        db.flush()


# --- Сеансы клиринга ------------------------------------------------------------

def _run(db, **kwargs):
    run = m.ClearingRun(started_at=NOW, status="done", tx_count=0, total_amount=0, **kwargs)
    db.add(run)
    db.flush()
    return run


def test_run_is_manual_by_default(db):
    run = _run(db)
    db.expire(run)
    assert run.trigger == m.ClearingTrigger.manual
    assert run.scheduled_for is None


def test_scheduled_run_has_slot(db):
    run = _run(db, trigger=m.ClearingTrigger.scheduled, scheduled_for=NOW)
    db.expire(run)
    assert (run.trigger, run.scheduled_for) == (m.ClearingTrigger.scheduled, NOW)


@pytest.mark.parametrize("trigger,slot", [
    (m.ClearingTrigger.scheduled, None),  # по расписанию без слота
    (m.ClearingTrigger.manual, NOW),      # ручной со слотом
])
def test_slot_matches_trigger(db, trigger, slot):
    db.add(m.ClearingRun(started_at=NOW, status="done", tx_count=0, total_amount=0, trigger=trigger, scheduled_for=slot))
    with pytest.raises(IntegrityError):
        db.flush()


def test_one_run_per_slot(db):
    """Два сеанса на один слот расписания невозможны даже при двух планировщиках."""
    _run(db, trigger=m.ClearingTrigger.scheduled, scheduled_for=NOW)
    db.add(m.ClearingRun(started_at=NOW, status="done", tx_count=0, total_amount=0,
                         trigger=m.ClearingTrigger.scheduled, scheduled_for=NOW))
    with pytest.raises(IntegrityError):
        db.flush()


def test_many_manual_runs(db):
    _run(db)
    _run(db)
    assert db.scalar(select(text("count(*)")).select_from(m.ClearingRun)) == 2


# --- Переход с базы MVP ---------------------------------------------------------

def test_upgrade_from_mvp_with_data(database_url):
    """База MVP с участником и сеансом клиринга обновляется без потерь."""
    cfg = Config(str(SERVER_DIR / "alembic.ini"))
    cfg.attributes["database_url"] = database_url
    engine = create_engine(database_url)
    try:
        command.downgrade(cfg, "0001")
        pid, key = uuid.uuid4(), _key()
        with engine.begin() as conn:
            conn.execute(text("INSERT INTO participants (id, name, public_key, status) VALUES (:id, 'Андрей', :key, 'active')"),
                         {"id": pid, "key": key})
            conn.execute(text("INSERT INTO clearing_runs (started_at, tx_count, total_amount, status) "
                              "VALUES (now(), 3, 21550, 'done')"))
        run_migrations(database_url)
        with engine.begin() as conn:
            row = conn.execute(text("SELECT public_key, sync_public_key FROM participants WHERE id = :id"), {"id": pid}).one()
            run = conn.execute(text("SELECT trigger, scheduled_for, tx_count FROM clearing_runs")).one()
        assert row == (key, None)
        assert run == ("manual", None, 3)
    finally:
        run_migrations(database_url)
        from app.cli import grant_app_role

        with engine.begin() as conn:
            grant_app_role(conn, APP_ROLE)
        engine.dispose()
