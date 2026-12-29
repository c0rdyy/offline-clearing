"""Запросы для страниц администратора (только чтение)."""

from __future__ import annotations

import uuid
from dataclasses import dataclass

from sqlalchemy import func, or_, select
from sqlalchemy.orm import Session

from ..db.models import (
    Account,
    AdminAuditLog,
    Admin,
    Certificate,
    ClearingPosition,
    ClearingRun,
    ClearingTransfer,
    Debt,
    LedgerEntry,
    Participant,
    SyncState,
    Transaction,
    Violation,
    ViolationTransaction,
)
from .clearing import awaiting_clearing
from .errors import NotFound


@dataclass
class ParticipantRow:
    participant: Participant
    account: Account
    cert_valid_until: object
    debt: int


def participants(db: Session) -> list[ParticipantRow]:
    last_cert = (
        select(Certificate.participant_id, func.max(Certificate.valid_until).label("valid_until"))
        .group_by(Certificate.participant_id)
        .subquery()
    )
    debts = select(Debt.participant_id, func.sum(Debt.amount).label("debt")).group_by(Debt.participant_id).subquery()
    rows = db.execute(
        select(Participant, Account, last_cert.c.valid_until, func.coalesce(debts.c.debt, 0))
        .join(Account, Account.participant_id == Participant.id)
        .outerjoin(last_cert, last_cert.c.participant_id == Participant.id)
        .outerjoin(debts, debts.c.participant_id == Participant.id)
        .order_by(Participant.created_at, Participant.name)
    ).all()
    return [ParticipantRow(p, a, vu, int(d)) for p, a, vu, d in rows]


def participant_names(db: Session) -> dict[uuid.UUID, str]:
    return dict(db.execute(select(Participant.id, Participant.name)).all())


@dataclass
class ParticipantCard:
    participant: Participant
    account: Account
    sync: SyncState | None
    certificates: list[Certificate]
    transactions: list[Transaction]
    ledger: list[LedgerEntry]
    violations: list[Violation]
    debt: int


def participant_card(db: Session, participant_id: uuid.UUID, limit: int = 200) -> ParticipantCard:
    participant = db.get(Participant, participant_id)
    if participant is None:
        raise NotFound("participant_not_found", "Участник не найден")
    account = db.scalars(select(Account).where(Account.participant_id == participant_id)).one()
    return ParticipantCard(
        participant=participant,
        account=account,
        sync=db.get(SyncState, participant_id),
        certificates=list(db.scalars(
            select(Certificate).where(Certificate.participant_id == participant_id).order_by(Certificate.serial.desc()).limit(20)
        )),
        transactions=list(db.scalars(
            select(Transaction)
            .where(or_(Transaction.payer_id == participant_id, Transaction.payee_id == participant_id))
            .order_by(Transaction.created_at.desc(), Transaction.received_at.desc())
            .limit(limit)
        )),
        ledger=list(db.scalars(
            select(LedgerEntry).where(LedgerEntry.account_id == account.id).order_by(LedgerEntry.id.desc()).limit(limit)
        )),
        violations=list(db.scalars(
            select(Violation).where(Violation.participant_id == participant_id).order_by(Violation.id)
        )),
        debt=int(db.scalar(select(func.coalesce(func.sum(Debt.amount), 0)).where(Debt.participant_id == participant_id))),
    )


TRANSACTIONS_LIMIT = 200


def transactions(db: Session, limit: int = TRANSACTIONS_LIMIT) -> list[Transaction]:
    """Последние транзакции всех участников по времени оформления."""
    return list(db.scalars(
        select(Transaction).order_by(Transaction.created_at.desc(), Transaction.received_at.desc()).limit(limit)
    ))


def audit_log(db: Session, limit: int = 500) -> list[tuple[AdminAuditLog, str | None]]:
    return list(db.execute(
        select(AdminAuditLog, Admin.login)
        .outerjoin(Admin, Admin.id == AdminAuditLog.admin_id)
        .order_by(AdminAuditLog.id.desc())
        .limit(limit)
    ).all())


@dataclass
class ViolationRow:
    violation: Violation
    participant: Participant
    evidence: list[Transaction]
    debt: int


def violations(db: Session) -> list[ViolationRow]:
    rows = db.execute(
        select(Violation, Participant).join(Participant, Participant.id == Violation.participant_id)
        .order_by(Violation.id.desc())
    ).all()
    evidence: dict[int, list[Transaction]] = {}
    for vid, tx in db.execute(
        select(ViolationTransaction.violation_id, Transaction)
        .join(Transaction, Transaction.tx_hash == ViolationTransaction.tx_hash)
        .order_by(Transaction.seq, Transaction.received_at)
    ).all():
        evidence.setdefault(vid, []).append(tx)
    debts = dict(db.execute(select(Debt.violation_id, func.sum(Debt.amount)).group_by(Debt.violation_id)).all())
    return [ViolationRow(v, p, evidence.get(v.id, []), int(debts.get(v.id, 0))) for v, p in rows]


@dataclass
class PendingSummary:
    tx_count: int
    amount: int


def pending_clearing(db: Session) -> PendingSummary:
    count, amount = db.execute(
        select(func.count(), func.coalesce(func.sum(Transaction.amount), 0)).where(awaiting_clearing())
    ).one()
    return PendingSummary(int(count), int(amount))


def last_clearing_failure(db: Session) -> AdminAuditLog | None:
    """Последняя неудачная попытка клиринга по расписанию (запись clearing_failed)."""
    return db.scalar(
        select(AdminAuditLog).where(AdminAuditLog.action == "clearing_failed").order_by(AdminAuditLog.id.desc()).limit(1)
    )


def clearing_runs(db: Session, limit: int = 100) -> list[ClearingRun]:
    return list(db.scalars(select(ClearingRun).order_by(ClearingRun.id.desc()).limit(limit)))


@dataclass
class RunDetails:
    run: ClearingRun
    positions: list[tuple[ClearingPosition, Account]]
    transfers: list[ClearingTransfer]
    started_by: str | None


def clearing_run(db: Session, run_id: int) -> RunDetails:
    run = db.get(ClearingRun, run_id)
    if run is None:
        raise NotFound("run_not_found", "Сеанс клиринга не найден")
    positions = list(db.execute(
        select(ClearingPosition, Account)
        .join(Account, Account.participant_id == ClearingPosition.participant_id)
        .where(ClearingPosition.run_id == run_id)
        .order_by(ClearingPosition.net)
    ).all())
    transfers = list(db.scalars(select(ClearingTransfer).where(ClearingTransfer.run_id == run_id).order_by(ClearingTransfer.id)))
    login = db.scalar(select(Admin.login).where(Admin.id == run.started_by)) if run.started_by else None
    return RunDetails(run, positions, transfers, login)
