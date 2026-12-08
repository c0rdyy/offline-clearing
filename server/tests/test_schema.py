"""B2: миграция применяется к пустой базе, ограничения на месте."""

import hashlib
import uuid
from datetime import datetime, timedelta, timezone

import pytest
from alembic.autogenerate import compare_metadata
from alembic.migration import MigrationContext
from sqlalchemy import create_engine, select, text
from sqlalchemy.exc import IntegrityError

from app.db import models as m
from conftest import run_migrations

NOW = datetime(2026, 12, 1, tzinfo=timezone.utc)


def test_models_match_migration(app):
    with app.state.engine.connect() as conn:
        diff = compare_metadata(MigrationContext.configure(conn), m.Base.metadata)
    assert diff == []


def test_reference_data(db):
    operator = db.scalars(select(m.Account).where(m.Account.kind == m.AccountKind.operator_compensation)).all()
    assert len(operator) == 1
    assert db.get(m.Setting, "cert_validity_days").value == "7"


def test_downgrade_and_upgrade_again(database_url):
    """Миграция обратима и снова применяется к пустой базе."""
    engine = create_engine(database_url)
    from alembic import command
    from alembic.config import Config
    from conftest import SERVER_DIR

    cfg = Config(str(SERVER_DIR / "alembic.ini"))
    cfg.attributes["database_url"] = database_url
    command.downgrade(cfg, "base")
    with engine.connect() as conn:
        left = conn.execute(text("SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tablename <> 'alembic_version'")).scalar()
    assert left == 0
    run_migrations(database_url)
    # Как в docker compose: после миграций владелец заново выдает права приложению.
    from app.cli import grant_app_role
    from conftest import APP_ROLE

    with engine.begin() as conn:
        grant_app_role(conn, APP_ROLE)
    engine.dispose()


def _participant(db, status=m.ParticipantStatus.active):
    p = m.Participant(name="A", status=status, public_key=bytes([4]) + uuid.uuid4().bytes * 4 if status != m.ParticipantStatus.pending else None)
    db.add(p)
    db.flush()
    return p


def _certificate(db, participant, serial=None):
    c = m.Certificate(participant_id=participant.id, spend_cap=100, valid_from=NOW, valid_until=NOW + timedelta(days=7), raw=bytes(174))
    if serial is not None:
        c.serial = serial
    db.add(c)
    db.flush()
    return c


def _tx(db, payer, payee, cert, seq=1, body=b"body", raw=None):
    raw = raw or (body.ljust(113, b"\0") + uuid.uuid4().bytes * 4)
    t = m.Transaction(
        tx_hash=hashlib.sha256(raw).digest(), body_hash=hashlib.sha256(body).digest(), tx_id=uuid.uuid4(),
        payer_id=payer.id, payee_id=payee.id, amount=10, cumulative=10 * seq, seq=seq, prev_hash=bytes(32),
        created_at=NOW, cert_serial=cert.serial, raw=raw, first_submitted_by=payee.id,
    )
    db.add(t)
    db.flush()
    return t


def test_certificate_serial_from_sequence_and_unique(db):
    a = _participant(db)
    c1, c2 = _certificate(db, a), _certificate(db, a)
    assert (c1.serial, c2.serial) == (1, 2)
    with pytest.raises(IntegrityError):
        _certificate(db, a, serial=1)


def test_transaction_body_hash_unique(db):
    a, b = _participant(db), _participant(db)
    cert = _certificate(db, a)
    _tx(db, a, b, cert, body=b"same body")
    with pytest.raises(IntegrityError):
        _tx(db, a, b, cert, body=b"same body")  # другая подпись, то же тело


def test_payer_seq_not_unique(db):
    """Две транзакции с одним (payer_id, seq) сохраняются как доказательство."""
    a, b = _participant(db), _participant(db)
    cert = _certificate(db, a)
    _tx(db, a, b, cert, seq=1, body=b"first")
    _tx(db, a, b, cert, seq=1, body=b"second")
    assert db.scalar(select(text("count(*)")).select_from(m.Transaction)) == 2


@pytest.mark.parametrize("field,value", [("balance", -1), ("reserved", -1), ("cleared_paid", -1)])
def test_participant_account_nonnegative(db, field, value):
    a = _participant(db)
    db.add(m.Account(participant_id=a.id, kind=m.AccountKind.participant, **{field: value}))
    with pytest.raises(IntegrityError):
        db.flush()


def test_operator_account_may_go_negative_and_is_single(db):
    op = db.scalars(select(m.Account).where(m.Account.kind == m.AccountKind.operator_compensation)).one()
    op.balance = -500
    db.flush()
    db.add(m.Account(kind=m.AccountKind.operator_compensation))
    with pytest.raises(IntegrityError):
        db.flush()


def test_active_participant_needs_key(db):
    db.add(m.Participant(name="X", status=m.ParticipantStatus.active))
    with pytest.raises(IntegrityError):
        db.flush()


def test_public_key_unique(db):
    key = bytes([4]) + bytes(64)
    db.add(m.Participant(name="X", status=m.ParticipantStatus.active, public_key=key))
    db.flush()
    db.add(m.Participant(name="Y", status=m.ParticipantStatus.active, public_key=key))
    with pytest.raises(IntegrityError):
        db.flush()
