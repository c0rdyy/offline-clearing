"""Пополнение резерва со свободного счета."""

from __future__ import annotations

import uuid
from dataclasses import dataclass

from cryptography.hazmat.primitives.asymmetric import ec
from sqlalchemy import select
from sqlalchemy.orm import Session

from ..db import models as m
from ..formatting import money
from . import certificates, ledger
from .errors import Conflict, Forbidden, NotFound
from .participants import check_amount, lock_participants


@dataclass
class TopUpResult:
    """Результат пополнения резерва."""

    account: m.Account
    certificate: m.Certificate


def top_up(db: Session, node_key: ec.EllipticCurvePrivateKey, participant_id: uuid.UUID, amount: int) -> TopUpResult:
    """Переводит сумму со свободного счета в резерв и выдает новый сертификат."""
    check_amount(amount)
    with db.begin():
        participant = db.scalar(lock_participants(select(m.Participant).where(m.Participant.id == participant_id)))
        if participant is None:
            raise NotFound("participant_not_found", "Участник не найден")
        if participant.status == m.ParticipantStatus.suspended:
            raise Forbidden("suspended", "Участник приостановлен: пополнение резерва недоступно")
        if participant.status != m.ParticipantStatus.active:
            raise Forbidden("not_registered", "Участник еще не зарегистрирован")
        account = ledger.account_for_update(db, participant_id)
        if account.balance < amount:
            raise Conflict("insufficient_funds", f"На счете недостаточно средств: доступно {money(account.balance)}",
                           available=account.balance)
        ledger.apply(db, account, m.LedgerKind.reserve, amount, balance_delta=-amount, reserved_delta=amount)
        cert = certificates.issue(db, node_key, participant, account)
    return TopUpResult(account, cert)
