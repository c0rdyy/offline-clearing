"""Одновременные запросы: деньги не списываются дважды, платежи не теряются и не дублируются."""

import threading
import time
from concurrent.futures import ThreadPoolExecutor

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import func, select

from app.db.models import Account, ClearingRun, ParticipantStatus, Participant, Transaction, Violation
from app.services import clearing
from app.services import sync as sync_service
from helpers import new_participant, registered_device, signed_post, Device


@pytest.fixture
def parallel(app):
    """Выполнить функции одновременно; каждая получает собственный HTTP-клиент."""

    def run(*functions):
        def call(function):
            with TestClient(app, base_url="https://testserver", raise_server_exceptions=False) as own:
                return function(own)

        with ThreadPoolExecutor(len(functions)) as pool:
            return [f.result(timeout=30) for f in [pool.submit(call, fn) for fn in functions]]

    return run


def clear(app):
    with app.state.session_factory() as session:
        return clearing.run_clearing(session, None).tx_count


def test_one_code_registers_one_device(app, client, clock, parallel, db):
    _, code = new_participant(app, "Алиса", 1_000)
    devices = [Device(str(i)) for i in range(4)]
    responses = parallel(*[lambda c, d=d: d.register(c, code, 500) for d in devices])
    assert sorted(r.status_code for r in responses) == [200, 404, 404, 404]
    account = db.scalar(select(Account).join(Participant).where(Participant.name == "Алиса"))
    assert (account.balance, account.reserved) == (500, 500)


def test_parallel_top_ups_never_overdraw(app, client, clock, parallel, db):
    device = registered_device(app, client, "Алиса", deposit=1_000, reserve=100)
    payload = {"participant_id": str(device.participant_id), "amount": 400}
    responses = parallel(*[lambda c: signed_post(c, "/api/v1/reserve/top-up", payload, device.key)] * 4)
    assert sorted(r.status_code for r in responses) == [200, 200, 409, 409]
    account = db.scalar(select(Account).where(Account.participant_id == device.participant_id))
    assert (account.balance, account.reserved) == (100, 900)


def test_repeated_sync_of_both_sides_stores_payment_once(app, client, clock, parallel, db):
    payer = registered_device(app, client, "Алиса")
    payee = registered_device(app, client, "Борис")
    for amount in range(1, 21):
        payee.receive(payer.pay(payee, amount, clock.now), payer, clock.now)
    responses = parallel(*[lambda c, d=d: d.sync(c, from_index=0) for d in (payer, payee, payer, payee)])
    assert [r.status_code for r in responses] == [200] * 4
    assert sum(r.json()["stored"] for r in responses) == 20
    assert db.scalar(select(func.count()).select_from(Transaction)) == 20
    assert db.scalar(select(func.count()).select_from(Violation)) == 0


def test_double_spend_found_when_receivers_sync_together(app, client, clock, parallel, db):
    payer = registered_device(app, client, "Нарушитель")
    first, second = registered_device(app, client, "Б"), registered_device(app, client, "В")
    first.receive(payer.pay(first, 300, clock.now, record=False), payer, clock.now)
    second.receive(payer.pay(second, 300, clock.now, record=False), payer, clock.now)
    responses = parallel(first.sync, second.sync)
    assert [r.status_code for r in responses] == [200, 200]
    assert db.scalar(select(func.count()).select_from(Violation)) == 1
    assert db.get(Participant, payer.participant_id).status == ParticipantStatus.suspended


def test_parallel_clearing_executes_each_payment_once(app, client, clock, parallel, db):
    payer = registered_device(app, client, "Алиса", deposit=50_000, reserve=50_000)
    payee = registered_device(app, client, "Борис", deposit=1, reserve=1)
    for _ in range(10):
        payer.pay(payee, 100, clock.now)
    payer.sync(client)
    counts = parallel(*[lambda c: clear(app)] * 4)
    assert sorted(counts) == [0, 0, 0, 10]
    assert db.scalar(select(func.count()).select_from(ClearingRun)) == 4
    balance = dict(db.execute(select(Account.participant_id, Account.balance)).all())
    assert balance[payee.participant_id] == 1_000


def test_clearing_during_sync_loses_nothing(app, client, clock, parallel, db):
    payer = registered_device(app, client, "Алиса", deposit=50_000, reserve=50_000)
    payee = registered_device(app, client, "Борис", deposit=1, reserve=1)
    for _ in range(200):
        payer.pay(payee, 10, clock.now)
    parallel(lambda c: payer.sync(c, limit=200), *[lambda c: clear(app)] * 3)
    clear(app)
    balance = dict(db.execute(select(Account.participant_id, Account.balance)).all())
    assert balance[payee.participant_id] == 2_000
    assert db.scalar(select(func.count()).select_from(Transaction).where(Transaction.cleared_run_id.is_(None))) == 0


def test_payer_and_payee_sync_at_the_same_time(app, client, clock, parallel, monkeypatch):
    first, second = registered_device(app, client, "Алиса"), registered_device(app, client, "Борис")
    # Строки блокируются по возрастанию id, поэтому опасен случай, когда id получателя меньше.
    payee, payer = sorted((first, second), key=lambda d: d.participant_id)
    payee.receive(payer.pay(payee, 100, clock.now), payer, clock.now)

    payer_locked = threading.Event()
    store = sync_service._store

    def slow_store(db, accepted, submitted_by, now):
        if submitted_by == payer.participant_id:
            payer_locked.set()
            time.sleep(0.5)
        return store(db, accepted, submitted_by, now)

    monkeypatch.setattr(sync_service, "_store", slow_store)

    def sync_payee(own):
        payer_locked.wait(5)
        return payee.sync(own)

    responses = parallel(payer.sync, sync_payee)
    assert [r.status_code for r in responses] == [200, 200]
    assert [r.json()["stored"] for r in responses] == [1, 0]


def test_top_up_during_clearing(app, client, clock, parallel, db, monkeypatch):
    """Пополнение, начатое посреди сеанса, ждет его окончания, а не прерывает."""
    payer = registered_device(app, client, "Алиса", deposit=1_000, reserve=400)
    payee = registered_device(app, client, "Борис")
    payer.pay(payee, 100, clock.now)
    payer.sync(client)

    accounts_locked = threading.Event()
    transfers = clearing.transfers

    def slow_transfers(positions):
        accounts_locked.set()
        time.sleep(0.5)
        return transfers(positions)

    monkeypatch.setattr(clearing, "transfers", slow_transfers)

    def top_up(own):
        accounts_locked.wait(5)
        payload = {"participant_id": str(payer.participant_id), "amount": 200}
        return signed_post(own, "/api/v1/reserve/top-up", payload, payer.key).status_code

    assert parallel(lambda c: clear(app), top_up) == [1, 200]
    account = db.scalar(select(Account).where(Account.participant_id == payer.participant_id))
    assert (account.balance, account.reserved) == (400, 500)
