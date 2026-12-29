"""Граничные значения REST API: размер запроса, предел пакета, доступный остаток, порядок операций."""

import uuid

import pytest
from sqlalchemy import select

from app.db.models import Account
from app.services import clearing
from helpers import Device, new_participant, registered_device, signed_post


def test_body_over_limit_rejected(app, client, clock):
    device = registered_device(app, client, "Алиса")
    response = signed_post(client, "/api/v1/sync", {"padding": "x" * 1_000_001}, device.key)
    assert response.status_code == 413
    assert response.json()["code"] == "too_large"


def test_register_with_whole_balance(app, client, clock):
    _, code = new_participant(app, "Алиса", 1_000)
    device = Device("Алиса")
    body = device.register(client, code, 1_000).json()
    assert (body["balance"], body["reserved"]) == (0, 1_000)


def test_register_one_kopeck_over_balance(app, client, clock):
    _, code = new_participant(app, "Алиса", 1_000)
    device = Device("Алиса")
    assert device.register(client, code, 1_001).json()["code"] == "insufficient_funds"
    # Отказ не расходует код: с меньшей суммой регистрация проходит.
    assert device.register(client, code, 1_000).status_code == 200


def top_up(client, device, amount):
    return signed_post(client, "/api/v1/reserve/top-up",
                       {"participant_id": str(device.participant_id), "amount": amount}, device.key)


def test_top_up_whole_free_balance(app, client, clock):
    device = registered_device(app, client, "Алиса", deposit=1_000, reserve=400)
    assert top_up(client, device, 601).json()["code"] == "insufficient_funds"
    body = top_up(client, device, 600).json()
    assert (body["balance"], body["reserved"], body["certificate"]["spend_cap"]) == (0, 1_000, 1_000)


@pytest.mark.parametrize("amount", [0, -1, 2**63, 1.5, "сто"])
def test_top_up_rejects_amount(app, client, clock, amount):
    device = registered_device(app, client, "Алиса")
    response = top_up(client, device, amount)
    assert response.status_code == 422
    assert response.json()["code"] == "invalid_request"


def test_pay_up_to_cap_then_top_up_and_pay_again(app, client, clock, db):
    payer = registered_device(app, client, "Алиса", deposit=1_000, reserve=500)
    payee = registered_device(app, client, "Борис")
    payer.pay(payee, 500, clock.now)
    with pytest.raises(Exception, match="лимит|предел"):
        payer.pay(payee, 1, clock.now)
    assert payer.sync(client).status_code == 200
    clearing.run_clearing(db, None)

    body = top_up(client, payer, 300).json()
    assert body["certificate"]["spend_cap"] == 800
    assert payer.sync(client).status_code == 200
    payer.pay(payee, 300, clock.now)
    assert payer.sync(client).json()["rejected"] == []
    clearing.run_clearing(db, None)
    account = db.scalar(select(Account).where(Account.participant_id == payer.participant_id))
    assert (account.balance, account.reserved, account.cleared_paid) == (200, 0, 800)


def test_sync_of_unknown_participant(app, client, clock):
    device = registered_device(app, client, "Алиса")
    payload = device.sync_payload() | {"participant_id": str(uuid.uuid4())}
    response = signed_post(client, "/api/v1/sync", payload, device.key)
    assert response.status_code == 404
    assert response.json()["code"] == "participant_not_found"


def test_batch_with_skipped_index_rejected(app, client, clock):
    payer = registered_device(app, client, "Алиса")
    payee = registered_device(app, client, "Борис")
    for _ in range(3):
        payer.pay(payee, 100, clock.now)
    payload = payer.sync_payload()
    del payload["entries"][1]
    response = signed_post(client, "/api/v1/sync", payload, payer.key)
    assert response.json()["code"] == "invalid_batch"
