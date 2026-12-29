"""B7: выявление нарушений при синхронизации, приостановка, страница нарушений (US-14, US-12)."""

import dataclasses
import uuid

import pytest
from sqlalchemy import select

from app import clock as clock_module
from app.db.models import Account, AccountKind, Participant, ParticipantStatus, Violation, ViolationKind, ViolationTransaction
from app.services import clearing, queries
from helpers import registered_device
from protocol import crypto


def violations(db):
    db.expire_all()
    return db.scalars(select(Violation).order_by(Violation.id)).all()


def evidence(db, violation):
    return set(db.scalars(select(ViolationTransaction.tx_hash).where(ViolationTransaction.violation_id == violation.id)))


def test_double_spend_from_two_receivers_detected(app, client, clock, db):
    """D отдает транзакцию с одним номером получателям E и F; каждый синхронизирует свою."""
    d = registered_device(app, client, "D", deposit=50_000, reserve=30_000)
    e, f = registered_device(app, client, "E"), registered_device(app, client, "F")
    clock.advance(60)
    to_e = d.pay(e, 30_000, clock.now)
    to_f = d.pay(f, 30_000, clock.now, last=None)  # приложение D подделано: номер 1 повторно
    assert to_e.seq == to_f.seq == 1
    e.receive(to_e, d, clock.now)
    f.receive(to_f, d, clock.now)

    assert e.sync(client).json()["rejected"] == []
    assert violations(db) == []  # одна транзакция — нарушения не видно

    body = f.sync(client).json()
    assert body["stored"] == 1 and body["status"] == "active"
    [v] = violations(db)
    assert (v.participant_id, v.kind, v.seq, v.detected_by) == (d.participant_id, ViolationKind.double_spend, 1, f.participant_id)
    assert evidence(db, v) == {to_e.tx_hash, to_f.tx_hash}  # обе подписанные транзакции сохранены

    payer = db.get(Participant, d.participant_id)
    assert payer.status == ParticipantStatus.suspended
    assert "повторное расходование" in payer.status_reason

    # Нарушитель больше не получает сертификат.
    response = d.sync(client).json()
    assert response["status"] == "suspended" and response["certificate"] is None

    # Повторная синхронизация не создает нарушение второй раз.
    f.synced_up_to = -1
    f.sync(client)
    assert len(violations(db)) == 1


def test_violation_page_shows_both_transactions(app, admin_client, clock, db):
    client = admin_client
    d = registered_device(app, client, "D")
    e, f = registered_device(app, client, "E"), registered_device(app, client, "F")
    clock.advance(60)
    to_e, to_f = d.pay(e, 1_000, clock.now), d.pay(f, 2_000, clock.now, last=None)
    e.receive(to_e, d, clock.now)
    f.receive(to_f, d, clock.now)
    e.sync(client)
    f.sync(client)
    page = client.get("/admin/violations")
    assert page.status_code == 200
    assert "Повторное расходование" in page.text
    assert to_e.tx_hash.hex() in page.text and to_f.tx_hash.hex() in page.text
    assert to_e.to_bytes().hex() in page.text


def test_chain_break_detected(app, client, clock, db):
    """Плательщик пропустил номер и не учел прошлый платеж в cumulative."""
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    first = a.pay(b, 1_000, clock.now)
    # Второй платеж «забывает» первый: seq 3 при cumulative только своего amount.
    skipped = dataclasses.replace(first, tx_id=uuid.uuid4(), seq=3, cumulative=1_500, amount=1_500, prev_hash=bytes(32))
    skipped = skipped.with_signature(crypto.sign(a.key, skipped.body()))
    b.receive(first, a, clock.now)
    b.receive(skipped, a, clock.now)
    b.sync(client)
    [v] = violations(db)
    assert (v.kind, v.seq) == (ViolationKind.chain_break, 3)
    assert db.get(Participant, a.participant_id).status == ParticipantStatus.suspended


def test_gap_alone_is_not_a_violation(app, client, clock, db):
    a, b, c = (registered_device(app, client, n) for n in "ABC")
    clock.advance(60)
    to_b = a.pay(b, 1_000, clock.now)
    to_c = a.pay(c, 1_000, clock.now)
    to_b2 = a.pay(b, 1_000, clock.now)
    b.receive(to_b, a, clock.now)
    b.receive(to_b2, a, clock.now)  # seq 1 и 3, номер 2 у C еще не синхронизирован
    b.sync(client)
    assert violations(db) == []
    c.receive(to_c, a, clock.now)
    c.sync(client)
    assert violations(db) == []


def test_cap_exceeded_detected(app, client, clock, db):
    a = registered_device(app, client, "A", reserve=10_000)
    b = registered_device(app, client, "B")
    clock.advance(60)
    tx = a.pay(b, 5_000, clock.now, record=False)
    over = dataclasses.replace(tx, amount=12_000, cumulative=12_000)
    over = over.with_signature(crypto.sign(a.key, over.body()))
    b.receive(over, a, clock.now)
    b.sync(client)
    [v] = violations(db)
    assert v.kind == ViolationKind.cap_exceeded


def payment_over_cap(payer, payee, amount, now):
    """Платеж измененного приложения: подпись верна, сумма больше предела сертификата."""
    tx = payer.pay(payee, 1, now, record=False)
    tx = dataclasses.replace(tx, amount=amount, cumulative=amount)
    tx = tx.with_signature(crypto.sign(payer.key, tx.body()))
    payee.receive(tx, payer, now)


def account_of(db, device):
    account = db.scalar(select(Account).where(Account.participant_id == device.participant_id))
    db.refresh(account)
    return account.balance, account.reserved, account.cleared_paid


@pytest.mark.parametrize("amount", [50_001, 100_000_000, 2**63 - 1])
def test_payment_over_cap_is_not_executed(app, client, clock, db, amount):
    violator, accomplice = registered_device(app, client, "Н"), registered_device(app, client, "С")
    payer, payee = registered_device(app, client, "А"), registered_device(app, client, "Б")
    payment_over_cap(violator, accomplice, amount, clock.now)
    assert accomplice.sync(client).status_code == 200
    payer.pay(payee, 100, clock.now)
    payer.sync(client)
    db.rollback()

    run = clearing.run_clearing(db, None)
    assert (run.tx_count, run.total_amount) == (1, 100)
    assert account_of(db, payee) == (50_100, 50_000, 0)
    assert account_of(db, violator) == account_of(db, accomplice) == (50_000, 50_000, 0)
    operator = db.scalar(select(Account.balance).where(Account.kind == AccountKind.operator_compensation))
    assert operator == 0
    assert [v.kind for v in violations(db)] == [ViolationKind.cap_exceeded]
    assert queries.pending_clearing(db).tx_count == 0


def test_payment_over_cap_does_not_start_scheduled_run(app, client, clock, db):
    violator, accomplice = registered_device(app, client, "Н"), registered_device(app, client, "С")
    payment_over_cap(violator, accomplice, 50_001, clock.now)
    accomplice.sync(client)
    db.rollback()
    assert clearing.run_scheduled(db, clock_module.now_dt()) == ("empty", None)


def test_payment_equal_to_cap_is_executed(app, client, clock, db):
    payer, payee = registered_device(app, client, "А"), registered_device(app, client, "Б")
    payer.pay(payee, 50_000, clock.now)
    payer.sync(client)
    db.rollback()
    clearing.run_clearing(db, None)
    assert account_of(db, payer) == (50_000, 0, 50_000)
    assert account_of(db, payee) == (100_000, 50_000, 0)


def test_tx_id_reuse_detected_and_both_kept(app, client, clock, db):
    """Два разных платежа с одним tx_id: ни один не теряется, регистрируется нарушение."""
    a, b, c = (registered_device(app, client, n) for n in "ABC")
    clock.advance(60)
    first = a.pay(b, 1_000, clock.now)
    second = a.pay(c, 1_000, clock.now, record=False)
    second = dataclasses.replace(second, tx_id=first.tx_id)
    second = second.with_signature(crypto.sign(a.key, second.body()))
    b.receive(first, a, clock.now)
    c.receive(second, a, clock.now)
    b.sync(client)
    c.sync(client)
    kinds = {v.kind for v in violations(db)}
    assert kinds == {ViolationKind.tx_id_reuse}
    [v] = violations(db)
    assert evidence(db, v) == {first.tx_hash, second.tx_hash}


def test_payer_self_sync_reveals_double_spend(app, client, clock, db):
    """Повторное расходование выявляется синхронизацией любой из сторон."""
    a, b, c = (registered_device(app, client, n) for n in "ABC")
    clock.advance(60)
    to_b = a.pay(b, 1_000, clock.now)
    to_c = a.pay(c, 1_000, clock.now, last=None)
    c.receive(to_c, a, clock.now)
    c.sync(client)
    a.sync(client)  # журнал A содержит обе транзакции
    [v] = violations(db)
    assert v.kind == ViolationKind.double_spend and v.detected_by == a.participant_id
    assert a.sync(client).json()["status"] == "suspended"
