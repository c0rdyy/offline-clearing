"""Одноразовые вызовы и регистрация по коду."""

import base64

from sqlalchemy import select

from app.db.models import Account, Certificate, LedgerEntry, LedgerKind, Participant, ParticipantStatus
from helpers import Device, b64, new_participant, signed_post
from protocol import crypto
from protocol.certificates import certificate_signature_valid


def test_challenge(client, clock):
    body = client.post("/api/v1/challenges").json()
    assert len(base64.b64decode(body["nonce"])) == 32
    assert body["expires_at"] == clock.now + 120


def test_register_by_code(app, client, clock, db, node_key):
    pid, code = new_participant(app, "Алиса", 100_000)
    device = Device("Алиса")
    response = device.register(client, code.lower(), 60_000)  # регистр букв в коде не важен
    assert response.status_code == 200, response.text
    body = response.json()
    assert device.participant_id == pid
    assert device.node_public_key == crypto.public_key_bytes(node_key)
    assert (body["balance"], body["reserved"]) == (40_000, 60_000)

    cert = device.cert
    assert certificate_signature_valid(cert, crypto.public_key_bytes(node_key))
    assert cert.participant_id == pid and cert.public_key == device.public_key
    assert cert.spend_cap == 60_000
    assert (cert.valid_from, cert.valid_until) == (clock.now, clock.now + 7 * 86400)

    participant = db.get(Participant, pid)
    assert participant.status == ParticipantStatus.active
    assert participant.public_key == device.public_key
    assert participant.registration_code_hash is None
    stored = db.scalar(select(Certificate))
    assert stored.raw == cert.to_bytes() and stored.serial == cert.serial
    entries = db.scalars(select(LedgerEntry).order_by(LedgerEntry.id)).all()
    assert [(e.kind, e.amount, e.balance_after, e.reserved_after) for e in entries] == [
        (LedgerKind.deposit, 100_000, 100_000, 0),
        (LedgerKind.reserve, 60_000, 40_000, 60_000),
    ]


def test_code_cannot_be_reused(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    assert Device("A").register(client, code, 1_000).status_code == 200
    response = Device("B").register(client, code, 1_000)
    assert response.status_code == 404
    assert response.json()["code"] == "invalid_code"


def test_wrong_code(app, client, clock):
    new_participant(app, "Алиса", 100_000)
    response = Device("A").register(client, "AAAAAAAA", 1_000)
    assert response.status_code == 404
    assert response.json()["message"] == "Код регистрации неверен или уже использован"


def test_expired_code(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    clock.advance(24 * 3600 + 1)
    response = Device("A").register(client, code, 1_000)
    assert response.status_code == 410
    assert response.json()["code"] == "code_expired"


def test_insufficient_funds(app, client, clock, db):
    pid, code = new_participant(app, "Алиса", 5_000)
    response = Device("A").register(client, code, 5_001)
    assert response.status_code == 409
    body = response.json()
    assert body["code"] == "insufficient_funds"
    assert "50,00" in body["message"]
    assert db.get(Participant, pid).status == ParticipantStatus.pending
    assert db.scalar(select(Account).where(Account.participant_id == pid)).reserved == 0
    assert db.scalar(select(Certificate)) is None


def test_expired_challenge(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device = Device("A")
    challenge = client.post("/api/v1/challenges").json()
    clock.advance(121)
    payload = {"registration_code": code, "public_key": b64(device.public_key), "reserve_amount": 1_000}
    response = signed_post(client, "/api/v1/participants/register", payload, device.key, challenge=challenge)
    assert response.status_code == 401
    assert response.json()["code"] == "challenge_expired"


def test_challenge_is_single_use(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device = Device("A")
    challenge = client.post("/api/v1/challenges").json()
    payload = {"registration_code": "WRONG000", "public_key": b64(device.public_key), "reserve_amount": 1_000}
    assert signed_post(client, "/api/v1/participants/register", payload, device.key, challenge=challenge).status_code == 404
    payload["registration_code"] = code
    response = signed_post(client, "/api/v1/participants/register", payload, device.key, challenge=challenge)
    assert response.status_code == 401
    assert response.json()["code"] == "challenge_used"


def test_signature_by_other_key_rejected(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device, other = Device("A"), Device("B")
    payload = {"registration_code": code, "public_key": b64(device.public_key), "reserve_amount": 1_000}
    response = signed_post(client, "/api/v1/participants/register", payload, other.key)
    assert response.status_code == 401
    assert response.json()["code"] == "bad_signature"


def test_tampered_body_rejected(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device = Device("A")
    payload = {"registration_code": code, "public_key": b64(device.public_key), "reserve_amount": 1_000}
    response = signed_post(client, "/api/v1/participants/register", payload, device.key,
                           tamper=lambda b: b.replace(b"1000", b"9000"))
    assert response.status_code == 401


def test_missing_signature_headers(client, clock):
    response = client.post("/api/v1/participants/register", json={})
    assert response.status_code == 401
    assert response.json()["code"] == "missing_signature"


def test_key_already_registered(app, client, clock):
    _, code1 = new_participant(app, "Алиса", 100_000)
    _, code2 = new_participant(app, "Борис", 100_000)
    device = Device("A")
    assert device.register(client, code1, 1_000).status_code == 200
    response = device.register(client, code2, 1_000)
    assert response.status_code == 409
    assert response.json()["code"] == "key_in_use"


def test_invalid_public_key(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device = Device("A")
    payload = {"registration_code": code, "public_key": b64(b"\x04" + bytes(64)), "reserve_amount": 1_000}
    response = signed_post(client, "/api/v1/participants/register", payload, device.key)
    assert response.status_code == 400
    assert response.json()["code"] == "invalid_public_key"


def test_node_info_uses_settings(client, db):
    from app.db.models import Setting

    db.get(Setting, "cert_validity_days").value = "3"
    db.commit()
    assert client.get("/api/v1/node").json()["cert_validity_days"] == 3
