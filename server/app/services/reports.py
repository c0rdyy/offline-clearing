"""Отчет о клиринге, который узел прикладывает к ответу на синхронизацию."""

from __future__ import annotations

import base64
import uuid

from sqlalchemy import or_, select
from sqlalchemy.orm import Session

from .. import clock
from ..db import models as m

MAX_CLEARED_HASHES = 5000


def clearing_report(db: Session, participant_id: uuid.UUID, known_run_id: int | None) -> dict | None:
    """Составляет отчет о последнем клиринге, в котором участвовал участник.

    Отчет содержит его позицию, переводы, остатки счета и хеши его транзакций, исполненных
    после сеанса known_run_id.
    """
    position = db.scalar(
        select(m.ClearingPosition).where(m.ClearingPosition.participant_id == participant_id)
        .order_by(m.ClearingPosition.run_id.desc()).limit(1)
    )
    if position is None:
        return None
    run = db.get(m.ClearingRun, position.run_id)
    account = db.scalars(select(m.Account).where(m.Account.participant_id == participant_id)).one()
    transfers = db.scalars(
        select(m.ClearingTransfer).where(
            m.ClearingTransfer.run_id == run.id,
            or_(m.ClearingTransfer.debtor_id == participant_id, m.ClearingTransfer.creditor_id == participant_id),
        ).order_by(m.ClearingTransfer.id)
    )
    cleared = db.scalars(
        select(m.Transaction.tx_hash)
        .where(
            or_(m.Transaction.payer_id == participant_id, m.Transaction.payee_id == participant_id),
            m.Transaction.cleared_run_id > (known_run_id or 0),
        )
        .order_by(m.Transaction.cleared_run_id, m.Transaction.received_at)
        .limit(MAX_CLEARED_HASHES)
    )
    return {
        "run_id": run.id,
        "finished_at": clock.to_ts(run.finished_at),
        "paid": position.paid,
        "received": position.received,
        "net": position.net,
        "transfers": [
            {"debtor_id": str(t.debtor_id), "creditor_id": str(t.creditor_id), "amount": t.amount} for t in transfers
        ],
        "balance": account.balance,
        "reserved": account.reserved,
        "cleared_paid": account.cleared_paid,
        "cleared_tx_hashes": [base64.b64encode(h).decode() for h in cleared],
    }
