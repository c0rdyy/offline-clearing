"""Клиринг на примерах из docs/04_Клиринг.md."""

from sqlalchemy import func, select

from app.db import models as m
from app.services import clearing
from app.services.clearing import Position, transfers
from conftest import page_csrf
from helpers import registered_device

RUB = 100


def accounts(db, *devices):
    db.expire_all()
    result = {}
    for d in devices:
        a = db.scalars(select(m.Account).where(m.Account.participant_id == d.participant_id)).one()
        result[d.name] = (a.balance, a.reserved, a.cleared_paid)
    return result


def run(app, admin_id=None):
    with app.state.session_factory() as session:
        return clearing.run_clearing(session, admin_id)


def three_participants(app, client, clock):
    """Участники из примера: резервы 1000, 500 и 500 ₽, свободный остаток пуст."""
    a = registered_device(app, client, "A", deposit=1000 * RUB, reserve=1000 * RUB)
    b = registered_device(app, client, "B", deposit=500 * RUB, reserve=500 * RUB)
    c = registered_device(app, client, "C", deposit=500 * RUB, reserve=500 * RUB)
    clock.advance(60)
    for payer, payee, amount in ((a, b, 500), (b, c, 300), (c, a, 200), (a, c, 100)):
        tx = payer.pay(payee, amount * RUB, clock.now)
        payee.receive(tx, payer, clock.now)
    for d in (a, b, c):
        assert d.sync(client).json()["rejected"] == []
    return a, b, c


def test_example_three_participants(app, client, clock, db):
    a, b, c = three_participants(app, client, clock)
    result = run(app)
    assert result.tx_count == 4 and result.total_amount == 1100 * RUB

    positions = {p.participant_id: p for p in db.scalars(select(m.ClearingPosition))}
    expected = {a: (600, 200, -400), b: (300, 500, 200), c: (200, 400, 200)}
    for device, (paid, received, net) in expected.items():
        p = positions[device.participant_id]
        assert (p.paid, p.received, p.net) == (paid * RUB, received * RUB, net * RUB)
    assert sum(p.net for p in positions.values()) == 0

    # Для каждого участника: резерв, свободный остаток, исполненные платежи.
    assert accounts(db, a, b, c) == {
        "A": (0, 600 * RUB, 600 * RUB),
        "B": (200 * RUB, 500 * RUB, 300 * RUB),
        "C": (200 * RUB, 500 * RUB, 200 * RUB),
    }
    # Новые пределы участники получают вместе с сертификатом при следующей синхронизации.
    for device, cap in ((a, 1200), (b, 800), (c, 700)):
        device.sync(client)
        assert device.cert.spend_cap == cap * RUB

    # Итоговые переводы: A должен по 200 ₽ участникам B и C.
    got = {(t.debtor_id, t.creditor_id, t.amount) for t in db.scalars(select(m.ClearingTransfer))}
    assert got == {(a.participant_id, b.participant_id, 200 * RUB), (a.participant_id, c.participant_id, 200 * RUB)}

    # На каждого участника приходится одна проводка.
    kinds = [(e.kind, e.amount) for e in db.scalars(select(m.LedgerEntry).where(m.LedgerEntry.run_id == result.id))]
    assert sorted(kinds) == sorted([(m.LedgerKind.clearing_debit, 400 * RUB), (m.LedgerKind.clearing_credit, 200 * RUB),
                                    (m.LedgerKind.clearing_credit, 200 * RUB)])


def test_violator_covered_by_reserve_balance_and_operator(app, client, clock, db):
    """У нарушителя 350 ₽, а заплатил он дважды по 300 ₽ платежами с одним номером."""
    d = registered_device(app, client, "D", deposit=350 * RUB, reserve=300 * RUB)
    e, f = registered_device(app, client, "E"), registered_device(app, client, "F")
    before = accounts(db, e, f)
    clock.advance(60)
    to_e = d.pay(e, 300 * RUB, clock.now)
    to_f = d.pay(f, 300 * RUB, clock.now, last=None)
    e.receive(to_e, d, clock.now)
    f.receive(to_f, d, clock.now)
    e.sync(client)
    f.sync(client)

    result = run(app)
    assert result.tx_count == 2  # исполняются и платежи нарушителя
    after = accounts(db, d, e, f)
    assert after["D"][:2] == (0, 0)
    assert after["E"][0] == before["E"][0] + 300 * RUB  # получатель получает деньги полностью
    assert after["F"][0] == before["F"][0] + 300 * RUB

    v = db.scalar(select(m.Violation))
    assert (v.covered_reserve, v.covered_balance, v.covered_operator) == (300 * RUB, 50 * RUB, 250 * RUB)
    debt = db.scalar(select(m.Debt))
    assert (debt.participant_id, debt.violation_id, debt.amount) == (d.participant_id, v.id, 250 * RUB)
    operator = db.scalar(select(m.Account).where(m.Account.kind == m.AccountKind.operator_compensation))
    assert operator.balance == -250 * RUB
    kinds = sorted(e.kind.value for e in db.scalars(select(m.LedgerEntry).where(m.LedgerEntry.run_id == result.id)))
    assert kinds == ["clearing_credit", "clearing_credit", "clearing_debit", "compensation", "violation_balance_debit"]


def test_each_transaction_cleared_once(app, client, clock, db):
    a, b, c = three_participants(app, client, clock)
    first = run(app)
    second = run(app)
    assert (first.tx_count, second.tx_count) == (4, 0)
    # Транзакция пришла позже, поэтому войдет в следующий сеанс.
    clock.advance(60)
    tx = a.pay(b, 10 * RUB, clock.now)
    a.sync(client)
    third = run(app)
    assert third.tx_count == 1
    db.expire_all()
    assert db.get(m.Transaction, tx.tx_hash).cleared_run_id == third.id
    assert db.scalar(select(func.count()).select_from(m.Transaction).where(m.Transaction.cleared_run_id.is_(None))) == 0


def test_clearing_is_atomic(app, client, clock, db, monkeypatch):
    three_participants(app, client, clock)

    def boom(*args, **kwargs):
        raise RuntimeError("сбой посреди сеанса")

    monkeypatch.setattr(clearing, "transfers", boom)
    try:
        run(app)
    except RuntimeError:
        pass
    db.expire_all()
    assert db.scalar(select(func.count()).select_from(m.ClearingRun)) == 0
    assert db.scalar(select(func.count()).select_from(m.Transaction).where(m.Transaction.cleared_run_id.isnot(None))) == 0
    assert db.scalar(select(func.sum(m.Account.cleared_paid))) == 0


def test_client_receives_clearing_report(app, client, clock, db):
    a, b, c = three_participants(app, client, clock)
    result = run(app)
    report = b.sync(client).json()["clearing_report"]
    assert report["run_id"] == result.id
    assert (report["paid"], report["received"], report["net"]) == (300 * RUB, 500 * RUB, 200 * RUB)
    assert report["transfers"] == [{"debtor_id": str(a.participant_id), "creditor_id": str(b.participant_id), "amount": 200 * RUB}]
    assert (report["balance"], report["reserved"]) == (200 * RUB, 500 * RUB)
    assert len(report["cleared_tx_hashes"]) == 2  # платежи от A к B и от B к C
    # Клиент сообщает, что этот сеанс ему известен, и новых исполненных транзакций нет.
    again = b.sync(client, known_clearing_run_id=result.id).json()["clearing_report"]
    assert again["cleared_tx_hashes"] == []


def test_transfers_fewer_than_nonzero_positions():
    import uuid

    ids = [uuid.uuid4() for _ in range(6)]
    nets = [-700, -300, 100, 200, 300, 400]
    positions = [Position(pid, paid=max(-n, 0), received=max(n, 0)) for pid, n in zip(ids, nets)]
    result = transfers(positions)
    assert len(result) < 6
    for pid, net in zip(ids, nets):
        out = sum(a for d, _, a in result if d == pid)
        inc = sum(a for _, c, a in result if c == pid)
        assert inc - out == net


def test_clearing_pages(app, admin_client, clock, db):
    three_participants(app, admin_client, clock)
    page = admin_client.get("/admin/clearing")
    assert "4 операции" in page.text
    confirm = admin_client.get("/admin/clearing/new").text
    assert '<div class="value">4</div>' in confirm and 'action="/admin/clearing"' in confirm
    response = admin_client.post("/admin/clearing", data={"csrf_token": page_csrf(admin_client, "/admin/clearing")},
                                 follow_redirects=False)
    assert response.status_code == 303
    run_page = admin_client.get(response.headers["location"])
    assert "4 операции" in run_page.text and "Завершён" in run_page.text
    assert "−400\u00a0₽" in run_page.text
    audit = db.scalars(select(m.AdminAuditLog).where(m.AdminAuditLog.action == "clearing_run")).one()
    assert audit.details["tx_count"] == 4
