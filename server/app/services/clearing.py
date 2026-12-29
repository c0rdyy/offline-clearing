"""Клиринг по нетто-позициям (docs/04_Клиринг.md).

Сеанс выполняется в одной транзакции базы: исполняется либо целиком, либо никак. В него
входят все сохраненные и еще не исполненные транзакции, каждая исполняется ровно один раз.
"""

from __future__ import annotations

import uuid
from dataclasses import dataclass
from datetime import datetime

from sqlalchemy import and_, exists, func, select, text, update
from sqlalchemy.orm import Session

from .. import clock
from ..db import models as m
from . import audit, ledger
from .errors import ServiceError

CLEARING_LOCK = 0x0C1EA2  # ключ блокировки, с которой сеансы не идут одновременно


@dataclass
class Position:
    """Сколько участник заплатил и получил за сеанс."""

    participant_id: uuid.UUID
    paid: int = 0
    received: int = 0

    @property
    def net(self) -> int:
        """Разница между полученным и заплаченным. У должника отрицательная."""
        return self.received - self.paid


def awaiting_clearing():
    """Условие отбора транзакций для сеанса: еще не исполнена и не превышает предел сертификата.

    Превышение предела честный получатель отклоняет (docs/02_Протокол.md, п. 4.2),
    поэтому такая транзакция означает сговор. Она хранится как доказательство
    нарушения, но не оплачивается: иначе недостающую сумму выплатил бы оператор.
    """
    within_cap = exists().where(m.Certificate.serial == m.Transaction.cert_serial,
                                m.Transaction.cumulative <= m.Certificate.spend_cap)
    return and_(m.Transaction.cleared_run_id.is_(None), within_cap)


def run_clearing(db: Session, admin_id: uuid.UUID | None) -> m.ClearingRun:
    """Проводит клиринг по команде администратора."""
    with db.begin():
        _lock(db)
        return _run(db, admin_id, m.ClearingTrigger.manual, None)


def run_scheduled(db: Session, slot: datetime) -> tuple[str, m.ClearingRun | None]:
    """Проводит клиринг по расписанию за слот slot.

    Возвращает результат и сеанс:

    - ran: сеанс проведен;
    - done: за этот слот сеанс уже был;
    - empty: исполнять нечего, сеанс не создан.

    Использует ту же блокировку, что и ручной запуск, поэтому сеансы не мешают друг другу.
    """
    with db.begin():
        _lock(db)
        existing = db.scalar(select(m.ClearingRun).where(m.ClearingRun.scheduled_for == slot))
        if existing is not None:
            return "done", existing
        pending = db.scalar(select(m.Transaction.tx_hash).where(awaiting_clearing()).limit(1))
        if pending is None:
            return "empty", None
        return "ran", _run(db, None, m.ClearingTrigger.scheduled, slot)


def _lock(db: Session) -> None:
    """Ждет завершения другого сеанса. Блокировка снимается вместе с транзакцией."""
    db.execute(text("SELECT pg_advisory_xact_lock(:key)"), {"key": CLEARING_LOCK})


def _run(db: Session, admin_id: uuid.UUID | None, trigger: m.ClearingTrigger, slot: datetime | None) -> m.ClearingRun:
    """Проводит сеанс. Транзакция уже открыта, блокировка получена."""
    now = clock.now_dt()
    run = m.ClearingRun(started_by=admin_id, started_at=now, status="running", tx_count=0, total_amount=0,
                        trigger=trigger, scheduled_for=slot)
    db.add(run)
    db.flush()

    # Все транзакции сеанса отмечаются одной командой. Те, что параллельная синхронизация
    # сохранит позже, войдут в следующий сеанс.
    tx_count = db.execute(
        update(m.Transaction).where(awaiting_clearing()).values(cleared_run_id=run.id)
        .execution_options(synchronize_session=False)
    ).rowcount

    positions = _positions(db, run.id)
    if sum(p.net for p in positions.values()) != 0:
        raise ServiceError("clearing_unbalanced", "Сумма нетто-позиций не равна нулю, сеанс отменен", status_code=500)

    _execute(db, run.id, positions)
    for debtor, creditor, amount in transfers(positions.values()):
        db.add(m.ClearingTransfer(run_id=run.id, debtor_id=debtor, creditor_id=creditor, amount=amount))
    for p in positions.values():
        db.add(m.ClearingPosition(run_id=run.id, participant_id=p.participant_id, paid=p.paid,
                                  received=p.received, net=p.net))

    run.tx_count = tx_count
    run.total_amount = sum(p.paid for p in positions.values())
    run.finished_at = clock.now_dt()
    run.status = "finished"
    details = {"run_id": run.id, "tx_count": tx_count, "total_amount": run.total_amount}
    if trigger == m.ClearingTrigger.scheduled:
        details.update(trigger="scheduled", slot=slot.isoformat())
    audit.record(db, admin_id, "clearing_run", **details)
    return run


def _positions(db: Session, run_id: int) -> dict[uuid.UUID, Position]:
    """Считает по транзакциям сеанса, сколько заплатил и получил каждый участник."""
    positions: dict[uuid.UUID, Position] = {}
    in_run = m.Transaction.cleared_run_id == run_id
    for payer, total in db.execute(
        select(m.Transaction.payer_id, func.sum(m.Transaction.amount)).where(in_run).group_by(m.Transaction.payer_id)
    ):
        positions.setdefault(payer, Position(payer)).paid = int(total)
    for payee, total in db.execute(
        select(m.Transaction.payee_id, func.sum(m.Transaction.amount)).where(in_run).group_by(m.Transaction.payee_id)
    ):
        positions.setdefault(payee, Position(payee)).received = int(total)
    return positions


def _execute(db: Session, run_id: int, positions: dict[uuid.UUID, Position]) -> None:
    """Изменяет счета: списывает позицию у должников и зачисляет кредиторам."""
    if not positions:
        return
    accounts = {
        a.participant_id: a
        for a in db.scalars(
            select(m.Account).where(m.Account.participant_id.in_(positions)).order_by(m.Account.id).with_for_update()
        )
    }
    operator = None
    for pid in sorted(positions, key=str):
        p, account = positions[pid], accounts[pid]
        # Предел сертификата равен cleared_paid + reserved и после клиринга не уменьшается.
        account.cleared_paid += p.paid
        if p.net > 0:
            ledger.apply(db, account, m.LedgerKind.clearing_credit, p.net, balance_delta=p.net, run_id=run_id)
        elif p.net < 0:
            operator = _cover_debit(db, run_id, account, -p.net, operator)
        else:
            account.updated_at = clock.now_dt()


def _cover_debit(db: Session, run_id: int, account: m.Account, amount: int, operator: m.Account | None):
    """Списывает долг участника: сначала из резерва, затем со свободного остатка.

    Если средств не хватило, остаток оплачивает оператор, а участник становится его должником.
    Возвращает счет оператора, чтобы не блокировать его повторно.
    """
    from_reserve = min(account.reserved, amount)
    from_balance = min(account.balance, amount - from_reserve)
    from_operator = amount - from_reserve - from_balance

    if from_reserve:
        ledger.apply(db, account, m.LedgerKind.clearing_debit, from_reserve, reserved_delta=-from_reserve, run_id=run_id)
    if from_balance:
        ledger.apply(db, account, m.LedgerKind.violation_balance_debit, from_balance, balance_delta=-from_balance, run_id=run_id)

    violation = db.scalar(
        select(m.Violation).where(m.Violation.participant_id == account.participant_id).order_by(m.Violation.id).limit(1)
    )
    if from_operator:
        operator = operator or ledger.operator_account_for_update(db)
        ledger.apply(db, operator, m.LedgerKind.compensation, from_operator, balance_delta=-from_operator, run_id=run_id)
        db.add(m.Debt(participant_id=account.participant_id, violation_id=violation.id if violation else None,
                      run_id=run_id, amount=from_operator))
    if violation is not None:
        violation.covered_reserve += from_reserve
        violation.covered_balance += from_balance
        violation.covered_operator += from_operator
    return operator


def transfers(positions) -> list[tuple[uuid.UUID, uuid.UUID, int]]:
    """Составляет перечень итоговых переводов между участниками.

    Долг каждого должника по очереди распределяется между кредиторами, начиная с самых крупных
    сумм. Переводов получается меньше, чем участников с ненулевой позицией.
    """
    debtors = sorted(((p.participant_id, -p.net) for p in positions if p.net < 0), key=lambda x: (-x[1], str(x[0])))
    creditors = sorted(((p.participant_id, p.net) for p in positions if p.net > 0), key=lambda x: (-x[1], str(x[0])))
    result = []
    i = j = 0
    debt = debtors[0][1] if debtors else 0
    credit = creditors[0][1] if creditors else 0
    while i < len(debtors) and j < len(creditors):
        amount = min(debt, credit)
        result.append((debtors[i][0], creditors[j][0], amount))
        debt -= amount
        credit -= amount
        if debt == 0:
            i += 1
            debt = debtors[i][1] if i < len(debtors) else 0
        if credit == 0:
            j += 1
            credit = creditors[j][1] if j < len(creditors) else 0
    return result
