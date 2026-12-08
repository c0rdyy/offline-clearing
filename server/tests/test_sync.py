"""B6: синхронизация журнала (US-6, T-7)."""

import base64
import dataclasses

from sqlalchemy import func, select

from app.db.models import Certificate, ParticipantStatus, Participant, SyncState, Transaction
from helpers import entry_json, registered_device, signed_post
from protocol import crypto
from protocol.receipt import SyncReceipt, receipt_signature_valid


def count_tx(db):
    db.expire_all()
    return db.scalar(select(func.count()).select_from(Transaction))


def test_sync_stores_and_issues_receipt_and_certificate(app, client, clock, db, node_key):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(3600)
    t1 = a.pay(b, 1_000, clock.now)
    t2 = a.pay(b, 2_500, clock.now)
    clock.advance(60)
    old_cert = a.cert

    response = a.sync(client)
    assert response.status_code == 200, response.text
    body = response.json()
    assert (body["stored"], body["duplicates"], body["rejected"]) == (2, 0, [])
    assert body["status"] == "active" and body["status_message"] is None

    receipt = SyncReceipt.from_bytes(base64.b64decode(body["receipt"]["raw"]))
    assert receipt_signature_valid(receipt, crypto.public_key_bytes(node_key))
    assert receipt.participant_id == a.participant_id
    assert receipt.accepted_up_to_index == body["receipt"]["accepted_up_to_index"] == 1
    assert receipt.last_entry_hash == a.journal[-1].entry_hash
    assert receipt.issued_at == clock.now

    # Новый сертификат: новый срок, тот же предел (клиринга еще не было).
    assert a.cert.serial != old_cert.serial
    assert a.cert.valid_from == clock.now and a.cert.valid_until == clock.now + 7 * 86400
    assert a.cert.spend_cap == old_cert.spend_cap

    stored = {t.tx_hash: t for t in db.scalars(select(Transaction))}
    assert set(stored) == {t1.tx_hash, t2.tx_hash}
    assert stored[t1.tx_hash].first_submitted_by == a.participant_id
    state = db.get(SyncState, a.participant_id)
    assert (state.last_entry_index, state.last_entry_hash) == (1, a.journal[-1].entry_hash)


def test_payee_sync_of_same_transactions_is_deduplicated(app, client, clock, db):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    t1 = a.pay(b, 1_000, clock.now)
    b.receive(t1, a, clock.now)
    assert a.sync(client).json()["stored"] == 1
    body = b.sync(client).json()
    assert (body["stored"], body["duplicates"]) == (0, 1)
    assert count_tx(db) == 1


def test_resending_same_batch_gives_same_result(app, client, clock, db):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    a.pay(b, 1_000, clock.now)
    a.pay(b, 1_000, clock.now)
    first = a.sync(client, from_index=0).json()
    second = a.sync(client, from_index=0).json()
    assert second["stored"] == 0 and second["rejected"] == []
    assert second["receipt"]["accepted_up_to_index"] == first["receipt"]["accepted_up_to_index"] == 1
    assert second["receipt"]["last_entry_hash"] == first["receipt"]["last_entry_hash"]
    assert count_tx(db) == 2


def test_resume_after_connection_loss(app, client, clock, db):
    """Узел принял часть пакета, но ответ потерялся: клиент повторяет с начала."""
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    for _ in range(5):
        a.pay(b, 100, clock.now)
    assert a.sync(client, limit=3).json()["receipt"]["accepted_up_to_index"] == 2
    a.synced_up_to = -1  # ответ не дошел до клиента
    body = a.sync(client).json()
    assert body["stored"] == 2
    assert body["receipt"]["accepted_up_to_index"] == 4
    assert count_tx(db) == 5


def test_batches_continue_from_last_confirmed(app, client, clock, db):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    for _ in range(7):
        a.pay(b, 100, clock.now)
    assert a.sync(client, limit=3).status_code == 200
    assert a.sync(client, limit=3).json()["receipt"]["accepted_up_to_index"] == 5
    assert a.sync(client, limit=3).json()["receipt"]["accepted_up_to_index"] == 6
    assert count_tx(db) == 7


def test_gap_in_journal_rejected(app, client, clock):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    for _ in range(3):
        a.pay(b, 100, clock.now)
    response = a.sync(client, from_index=1)
    assert response.status_code == 409
    assert response.json()["code"] == "sync_gap"
    assert response.json()["expected_from"] == 0


def test_resent_entry_with_other_hash_rejected(app, client, clock):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    a.pay(b, 100, clock.now)
    a.sync(client)
    # Клиент подменил уже принятую запись и прислал ее снова.
    a.journal.clear()
    a.sent.clear()
    a.pay(b, 999, clock.now)
    a.pay(b, 1, clock.now)
    response = a.sync(client, from_index=0)
    assert response.status_code == 409
    assert response.json()["code"] == "journal_mismatch"


def test_broken_entry_chain_rejects_batch(app, client, clock, db):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    for _ in range(3):
        a.pay(b, 100, clock.now)
    del a.journal[1]  # удалена запись журнала: цепочка entry_hash рвется
    a.journal[1] = dataclasses.replace(a.journal[1], index=1)
    response = a.sync(client)
    assert response.status_code == 409
    assert response.json()["code"] == "journal_chain"
    assert response.json()["index"] == 1
    assert count_tx(db) == 0
    assert db.get(SyncState, a.participant_id).last_entry_index == -1


def test_invalid_signature_entry_rejected_without_blocking_others(app, client, clock, db):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    good = a.pay(b, 100, clock.now)
    bad = a.pay(b, 200, clock.now, record=False)
    forged = bytearray(bad.to_bytes())
    forged[60] ^= 0xFF  # изменена сумма после подписи
    b.receive(good, a, clock.now)
    b.record("in", bytes(forged), clock.now, a.cert.to_bytes())
    body = b.sync(client).json()
    assert body["stored"] == 1
    assert body["rejected"] == [{"index": 1, "code": "transaction_signature", "message": "Подпись транзакции неверна"}]
    assert body["receipt"]["accepted_up_to_index"] == 1  # журнал принят целиком
    assert count_tx(db) == 1
    db.expire_all()
    assert db.get(Participant, a.participant_id).status == ParticipantStatus.active  # плательщика не обвиняют


def test_foreign_entry_rejected(app, client, clock):
    a, b, c = (registered_device(app, client, n) for n in "ABC")
    clock.advance(60)
    tx = a.pay(b, 100, clock.now)
    c.receive(tx, a, clock.now)  # C выдает чужой платеж за входящий
    body = c.sync(client).json()
    assert body["rejected"][0]["code"] == "not_own_entry"
    assert body["stored"] == 0


def test_unknown_certificate_rejected(app, client, clock):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    a.cert = dataclasses.replace(a.cert, serial=999)
    a.pay(b, 100, clock.now)
    body = a.sync(client).json()
    assert body["rejected"][0]["code"] == "unknown_certificate"


def test_transaction_outside_certificate_validity_rejected(app, client, clock):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(8 * 86400)
    tx = a.pay(b, 100, a.cert.valid_until - 60, record=False)
    forged_time = dataclasses.replace(tx, created_at=a.cert.valid_until + 3600)
    signed = forged_time.with_signature(crypto.sign(a.key, forged_time.body()))
    a.record("out", signed.to_bytes(), clock.now)
    body = a.sync(client).json()
    assert body["rejected"][0]["code"] == "certificate_expired"


def test_same_body_signed_twice_stored_once(app, client, clock, db):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    tx = a.pay(b, 100, clock.now)
    resigned = tx.with_signature(crypto.sign(a.key, tx.body()))
    assert resigned.tx_hash != tx.tx_hash
    b.receive(resigned, a, clock.now)
    a.sync(client)
    assert b.sync(client).json()["duplicates"] == 1
    assert count_tx(db) == 1


def test_suspended_participant_gets_no_certificate(app, client, clock, db):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    clock.advance(60)
    tx = a.pay(b, 100, clock.now)
    b.receive(tx, a, clock.now)
    db.get(Participant, b.participant_id).status = ParticipantStatus.suspended
    db.commit()
    certs_before = db.scalar(select(func.count()).select_from(Certificate))
    body = b.sync(client).json()
    assert body["status"] == "suspended"
    assert "приостановлен" in body["status_message"]
    assert body["certificate"] is None
    assert body["stored"] == 1  # входящий платеж все равно принят и пойдет в клиринг
    assert db.scalar(select(func.count()).select_from(Certificate)) == certs_before


def test_sync_requires_valid_signature(app, client, clock):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    response = signed_post(client, "/api/v1/sync", a.sync_payload(), b.key)
    assert response.status_code == 401
    assert response.json()["code"] == "bad_signature"


def test_unregistered_participant_cannot_sync(app, client, clock):
    from helpers import Device, new_participant

    pid, _ = new_participant(app, "P", 0)
    device = Device("P", participant_id=pid)
    response = signed_post(client, "/api/v1/sync", device.sync_payload(), device.key)
    assert response.status_code == 403


def test_batch_size_limited(app, client, clock):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    entry = entry_json(a.record("out", bytes(177), clock.now))
    payload = {"participant_id": str(a.participant_id), "from_index": 0, "entries": [entry] * 501}
    response = signed_post(client, "/api/v1/sync", payload, a.key)
    assert response.status_code == 422
