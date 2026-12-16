"""E2: ключ синхронизации в API (docs/10_Автосинхронизация_и_клиринг.md, раздел 2).

Регистрация с ключом синхронизации и X-Sync-Signature, привязка и замена ключа
через /participants/sync-key, заголовок X-Key в /sync, запрет пополнения
резерва ключом синхронизации (угроза У19).
"""

import json
import uuid

import pytest
from sqlalchemy import select

from app.db.models import Account, Participant
from app.services import participants
from helpers import Device, b64, new_participant, registered_device, signed_post
from protocol import crypto

REGISTER = "/api/v1/participants/register"
SYNC_KEY = "/api/v1/participants/sync-key"


def pub(key) -> bytes:
    return crypto.public_key_bytes(key)


def register_payload(device: Device, code: str, sync_key=None, reserve: int = 50_000) -> dict:
    payload = {"registration_code": code, "public_key": b64(device.public_key), "reserve_amount": reserve}
    if sync_key is not None:
        payload["sync_public_key"] = b64(pub(sync_key))
    return payload


def bind(client, device: Device, sync_key, *, prove_with=..., payment_key=None, headers=None):
    """Привязать ключ синхронизации: подпись ключом платежей и X-Sync-Signature."""
    payload = {"participant_id": str(device.participant_id), "sync_public_key": b64(pub(sync_key))}
    return signed_post(client, SYNC_KEY, payload, payment_key or device.key,
                       sync_key=sync_key if prove_with is ... else prove_with, headers=headers)


def sync_with(client, device: Device, key, key_kind: str | None):
    headers = {"X-Key": key_kind} if key_kind else None
    return signed_post(client, "/api/v1/sync", device.sync_payload(), key, headers=headers)


def error(response) -> tuple[int, str]:
    return response.status_code, response.json()["code"]


# --- Регистрация ---------------------------------------------------------------

def test_register_with_sync_key(app, client, clock, db):
    pid, code = new_participant(app, "Алиса", 100_000)
    device, sync_key = Device("Алиса"), crypto.generate_private_key()
    response = signed_post(client, REGISTER, register_payload(device, code, sync_key), device.key, sync_key=sync_key)
    assert response.status_code == 200, response.text
    participant = db.get(Participant, pid)
    assert participant.public_key == device.public_key
    assert participant.sync_public_key == pub(sync_key)


def test_register_without_sync_key_as_in_mvp(app, client, clock, db):
    pid, code = new_participant(app, "Алиса", 100_000)
    device = Device("Алиса")
    assert device.register(client, code, 50_000).status_code == 200
    assert db.get(Participant, pid).sync_public_key is None


def test_register_sync_key_needs_proof(app, client, clock, db):
    pid, code = new_participant(app, "Алиса", 100_000)
    device, sync_key = Device("Алиса"), crypto.generate_private_key()
    response = signed_post(client, REGISTER, register_payload(device, code, sync_key), device.key)
    assert error(response) == (401, "missing_sync_signature")
    assert db.get(Participant, pid).public_key is None


def test_register_wrong_sync_signature(app, client, clock, db):
    """Подпись чужим ключом не доказывает владение ключом синхронизации; код остается действующим."""
    pid, code = new_participant(app, "Алиса", 100_000)
    device, sync_key = Device("Алиса"), crypto.generate_private_key()
    response = signed_post(client, REGISTER, register_payload(device, code, sync_key), device.key,
                           sync_key=crypto.generate_private_key())
    assert error(response) == (401, "bad_sync_signature")
    assert db.get(Participant, pid).public_key is None
    retry = signed_post(client, REGISTER, register_payload(device, code, sync_key), device.key, sync_key=sync_key)
    assert retry.status_code == 200, retry.text


def test_register_sync_signature_not_base64(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device, sync_key = Device("Алиса"), crypto.generate_private_key()
    response = signed_post(client, REGISTER, register_payload(device, code, sync_key), device.key,
                           headers={"X-Sync-Signature": "%%%"})
    assert error(response) == (401, "bad_sync_signature")


def test_register_sync_signature_without_key(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device = Device("Алиса")
    response = signed_post(client, REGISTER, register_payload(device, code), device.key,
                           sync_key=crypto.generate_private_key())
    assert error(response) == (400, "unexpected_sync_signature")


def test_register_sync_key_bad_format(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device, sync_key = Device("Алиса"), crypto.generate_private_key()
    payload = register_payload(device, code, sync_key)
    payload["sync_public_key"] = b64(b"\x04" + b"\x00" * 64)
    response = signed_post(client, REGISTER, payload, device.key, sync_key=sync_key)
    assert error(response) == (400, "invalid_sync_public_key")


def test_register_sync_key_same_as_payment(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device = Device("Алиса")
    response = signed_post(client, REGISTER, register_payload(device, code, device.key), device.key,
                           sync_key=device.key)
    assert error(response) == (400, "sync_key_same_as_payment")


def test_register_sync_key_of_another_participant(app, client, clock):
    """Ключ синхронизации не может совпасть ни с чужим ключом синхронизации, ни с чужим ключом платежей."""
    first = registered_device(app, client, "A")
    taken_sync = crypto.generate_private_key()
    assert bind(client, first, taken_sync).status_code == 200
    for stolen in (taken_sync, first.key):
        _, code = new_participant(app, "Б", 100_000)
        device = Device("Б")
        response = signed_post(client, REGISTER, register_payload(device, code, stolen), device.key, sync_key=stolen)
        assert error(response) == (409, "sync_key_in_use")


def test_register_payment_key_taken_as_sync_key(app, client, clock):
    first = registered_device(app, client, "A")
    taken_sync = crypto.generate_private_key()
    assert bind(client, first, taken_sync).status_code == 200
    _, code = new_participant(app, "Б", 100_000)
    device = Device("Б", key=taken_sync)
    assert error(device.register(client, code, 1_000)) == (409, "key_in_use")


def test_register_with_x_key_sync_rejected(app, client, clock):
    _, code = new_participant(app, "Алиса", 100_000)
    device = Device("Алиса")
    response = signed_post(client, REGISTER, register_payload(device, code), device.key, headers={"X-Key": "sync"})
    assert error(response) == (403, "payment_key_required")


# --- Привязка ключа после регистрации ---------------------------------------------

def test_bind_sync_key_for_mvp_participant(app, client, clock, db):
    device = registered_device(app, client, "Андрей")
    sync_key = crypto.generate_private_key()
    response = bind(client, device, sync_key)
    assert response.status_code == 200, response.text
    assert response.json() == {"participant_id": str(device.participant_id), "sync_public_key": b64(pub(sync_key))}
    assert db.get(Participant, device.participant_id).sync_public_key == pub(sync_key)


def test_replace_sync_key(app, client, clock, db):
    """Замена ключа: после нее старый ключ синхронизации больше не принимается."""
    device = registered_device(app, client, "Андрей")
    old, new = crypto.generate_private_key(), crypto.generate_private_key()
    assert bind(client, device, old).status_code == 200
    assert bind(client, device, old).status_code == 200  # повтор того же ключа не ошибка
    assert bind(client, device, new).status_code == 200
    assert db.get(Participant, device.participant_id).sync_public_key == pub(new)
    assert error(sync_with(client, device, old, "sync")) == (401, "bad_signature")
    assert sync_with(client, device, new, "sync").status_code == 200


def test_bind_requires_payment_key_signature(app, client, clock, db):
    """Ключом синхронизации нельзя подменить ключ синхронизации: нужен ключ платежей."""
    device = registered_device(app, client, "Андрей")
    current, attacker = crypto.generate_private_key(), crypto.generate_private_key()
    assert bind(client, device, current).status_code == 200
    assert error(bind(client, device, attacker, payment_key=current, headers={"X-Key": "sync"})) == \
        (403, "payment_key_required")
    assert error(bind(client, device, attacker, payment_key=attacker)) == (401, "bad_signature")
    assert db.get(Participant, device.participant_id).sync_public_key == pub(current)


def test_bind_needs_sync_proof(app, client, clock, db):
    device = registered_device(app, client, "Андрей")
    sync_key = crypto.generate_private_key()
    assert error(bind(client, device, sync_key, prove_with=None)) == (401, "missing_sync_signature")
    assert error(bind(client, device, sync_key, prove_with=crypto.generate_private_key())) == \
        (401, "bad_sync_signature")
    assert db.get(Participant, device.participant_id).sync_public_key is None


def test_bind_rejects_bad_keys(app, client, clock):
    a = registered_device(app, client, "A")
    b = registered_device(app, client, "B")
    assert error(bind(client, a, a.key)) == (400, "sync_key_same_as_payment")
    assert error(bind(client, a, b.key)) == (409, "sync_key_in_use")
    b_sync = crypto.generate_private_key()
    assert bind(client, b, b_sync).status_code == 200
    assert error(bind(client, a, b_sync)) == (409, "sync_key_in_use")


def test_bind_unknown_or_unregistered(app, client, clock):
    pid, _ = new_participant(app, "Ожидает", 100_000)
    device, sync_key = Device("Ожидает", participant_id=pid), crypto.generate_private_key()
    assert error(bind(client, device, sync_key)) == (403, "not_registered")
    device.participant_id = uuid.uuid4()
    assert error(bind(client, device, sync_key)) == (404, "participant_not_found")


def test_bind_allowed_when_suspended(app, client, clock, db):
    """Приостановленный участник может включить автосинхронизацию, чтобы сдать журнал."""
    device = registered_device(app, client, "Андрей")
    with app.state.session_factory() as session:
        participants.suspend(session, None, device.participant_id, "проверка")
    sync_key = crypto.generate_private_key()
    assert bind(client, device, sync_key).status_code == 200
    response = sync_with(client, device, sync_key, "sync")
    assert response.status_code == 200
    assert response.json()["status"] == "suspended"


# --- Синхронизация и пополнение резерва ---------------------------------------------

def test_sync_with_payment_key_and_with_sync_key(app, client, clock):
    a = registered_device(app, client, "A")
    b = registered_device(app, client, "B")
    sync_key = crypto.generate_private_key()
    assert bind(client, b, sync_key).status_code == 200
    tx = a.pay(b, 1_000, clock.now)
    b.receive(tx, a, clock.now)

    by_sync = b.sync_payload()
    response = signed_post(client, "/api/v1/sync", by_sync, sync_key, headers={"X-Key": "sync"})
    assert response.status_code == 200, response.text
    assert response.json()["stored"] == 1
    # Ключ платежей по-прежнему подходит: с заголовком X-Key: payment и без заголовка, как в MVP.
    assert sync_with(client, a, a.key, "payment").status_code == 200
    assert sync_with(client, a, a.key, None).status_code == 200


def test_sync_key_header_without_bound_key(app, client, clock):
    device = registered_device(app, client, "A")
    response = sync_with(client, device, crypto.generate_private_key(), "sync")
    assert error(response) == (401, "sync_key_not_set")


def test_sync_with_mismatched_key_kind(app, client, clock):
    """Заголовок X-Key выбирает ключ: подпись другим ключом не проходит."""
    device = registered_device(app, client, "A")
    sync_key = crypto.generate_private_key()
    assert bind(client, device, sync_key).status_code == 200
    assert error(sync_with(client, device, device.key, "sync")) == (401, "bad_signature")
    assert error(sync_with(client, device, sync_key, "payment")) == (401, "bad_signature")


def test_unknown_key_kind(app, client, clock):
    device = registered_device(app, client, "A")
    assert error(sync_with(client, device, device.key, "admin")) == (400, "invalid_key_kind")


@pytest.mark.parametrize("key_kind", ["sync", "payment"])
def test_top_up_only_with_payment_key(app, client, clock, db, key_kind):
    """У19: ключ синхронизации не подтверждает операции с деньгами."""
    device = registered_device(app, client, "A", deposit=100_000, reserve=50_000)
    sync_key = crypto.generate_private_key()
    assert bind(client, device, sync_key).status_code == 200
    key = sync_key if key_kind == "sync" else device.key
    challenge = client.post("/api/v1/challenges").json()
    response = signed_post(client, "/api/v1/reserve/top-up",
                           {"participant_id": str(device.participant_id), "amount": 20_000}, key,
                           challenge=challenge, headers={"X-Key": key_kind})
    account = db.scalar(select(Account).where(Account.participant_id == device.participant_id))
    if key_kind == "sync":
        assert error(response) == (403, "payment_key_required")
        assert (account.balance, account.reserved) == (50_000, 50_000)
    else:
        assert response.status_code == 200, response.text
        assert (account.balance, account.reserved) == (30_000, 70_000)


def test_rejected_sync_key_request_keeps_challenge(app, client, clock):
    """Отказ payment_key_required не гасит вызов: тем же вызовом можно подписать правильным ключом."""
    device = registered_device(app, client, "A")
    sync_key = crypto.generate_private_key()
    assert bind(client, device, sync_key).status_code == 200
    challenge = client.post("/api/v1/challenges").json()
    payload = {"participant_id": str(device.participant_id), "amount": 1_000}
    rejected = signed_post(client, "/api/v1/reserve/top-up", payload, sync_key,
                           challenge=challenge, headers={"X-Key": "sync"})
    assert error(rejected) == (403, "payment_key_required")
    accepted = signed_post(client, "/api/v1/reserve/top-up", payload, device.key, challenge=challenge)
    assert accepted.status_code == 200, accepted.text
    assert json.loads(accepted.text)["reserved"] == 51_000
