"""Изменение остатков счета вместе с записью в историю движения средств."""

from __future__ import annotations

import uuid

from sqlalchemy import select
from sqlalchemy.orm import Session

from .. import clock
from ..db.models import Account, AccountKind, LedgerEntry, LedgerKind


def apply(
    db: Session,
    account: Account,
    kind: LedgerKind,
    amount: int,
    *,
    balance_delta: int = 0,
    reserved_delta: int = 0,
    run_id: int | None = None,
    tx_hash: bytes | None = None,
    admin_id: uuid.UUID | None = None,
) -> LedgerEntry:
    """Изменяет остаток и резерв счета и записывает это в историю.

    Счет должен быть уже заблокирован через SELECT ... FOR UPDATE. Уйти в минус участнику
    не дают ограничения базы.
    """
    account.balance += balance_delta
    account.reserved += reserved_delta
    account.updated_at = clock.now_dt()
    entry = LedgerEntry(
        account_id=account.id,
        kind=kind,
        amount=amount,
        balance_after=account.balance,
        reserved_after=account.reserved,
        run_id=run_id,
        tx_hash=tx_hash,
        admin_id=admin_id,
    )
    db.add(entry)
    return entry


def account_for_update(db: Session, participant_id: uuid.UUID) -> Account:
    """Блокирует и возвращает счет участника."""
    return db.scalars(select(Account).where(Account.participant_id == participant_id).with_for_update()).one()


def operator_account_for_update(db: Session) -> Account:
    """Блокирует и возвращает счет оператора."""
    return db.scalars(
        select(Account).where(Account.kind == AccountKind.operator_compensation).with_for_update()
    ).one()
