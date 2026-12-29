"""Случайные сценарии честных участников: деньги сохраняются, ложных нарушений нет.

Участники платят без сети, синхронизируются в произвольном порядке, часть ответов
узла теряется, клиринг запускается в произвольный момент. После любого сценария
итоговые остатки равны ручному расчету по списку платежей.
"""

import random

import pytest
from sqlalchemy import func, select

from app.db.models import Account, AccountKind, Debt, Violation
from app.services import clearing
from helpers import registered_device, signed_post

DEPOSIT, RESERVE = 100_000, 40_000


def lost_response_sync(client, device):
    """Узел принял журнал, но клиент не получил ответ и о приеме не знает."""
    signed_post(client, "/api/v1/sync", device.sync_payload(), device.key)


@pytest.mark.parametrize("seed", range(8))
def test_random_honest_history(app, client, clock, db, seed):
    rng = random.Random(seed)
    devices = [registered_device(app, client, f"У{i}", DEPOSIT, RESERVE) for i in range(5)]
    paid = {d.participant_id: 0 for d in devices}
    received = dict(paid)
    caps = {d.participant_id: d.cert.spend_cap for d in devices}

    def check_caps():
        for device in devices:
            assert device.cert.spend_cap >= caps[device.participant_id]
            caps[device.participant_id] = device.cert.spend_cap

    for _ in range(120):
        clock.advance(rng.randint(1, 600))
        action = rng.random()
        device = rng.choice(devices)
        if action < 0.6:
            payee = rng.choice([d for d in devices if d is not device])
            spent = device.sent[-1].cumulative if device.sent else 0
            available = device.cert.spend_cap - spent
            if available == 0:
                continue
            amount = rng.randint(1, max(1, available // 3))
            tx = device.pay(payee, amount, clock.now)
            paid[device.participant_id] += amount
            received[payee.participant_id] += amount
            # Получатель мог не отсканировать код: платеж все равно дойдет от плательщика.
            if rng.random() < 0.9:
                payee.receive(tx, device, clock.now)
        elif action < 0.85:
            assert device.sync(client, limit=rng.choice([1, 3, 500])).status_code == 200
        elif action < 0.93:
            lost_response_sync(client, device)
        else:
            clearing.run_clearing(db, None)
        check_caps()

    for device in devices:
        while device.synced_up_to < len(device.journal) - 1:
            response = device.sync(client)
            assert response.status_code == 200 and response.json()["rejected"] == []
    clearing.run_clearing(db, None)
    db.expire_all()

    assert db.scalar(select(func.count()).select_from(Violation)) == 0
    assert db.scalar(select(func.count()).select_from(Debt)) == 0
    accounts = {a.participant_id: a for a in db.scalars(select(Account).where(Account.kind == AccountKind.participant))}
    for device in devices:
        pid = device.participant_id
        account = accounts[pid]
        assert account.balance + account.reserved == DEPOSIT + received[pid] - paid[pid]
        assert account.cleared_paid == paid[pid]
    assert sum(a.balance + a.reserved for a in accounts.values()) == DEPOSIT * len(devices)
    operator = db.scalar(select(Account).where(Account.kind == AccountKind.operator_compensation))
    assert operator.balance == 0
