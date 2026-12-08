"""B7: выявление нарушений при синхронизации, приостановка, страница нарушений (US-14, US-12)."""

import dataclasses
import uuid

from sqlalchemy import select

from app.db.models import Participant, ParticipantStatus, Violation, ViolationKind, ViolationTransaction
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
