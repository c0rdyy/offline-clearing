"""Участники и их счета: создание, коды регистрации, зачисление средств, приостановка."""

from __future__ import annotations

import hashlib
import secrets
import uuid
from dataclasses import dataclass
from datetime import timedelta

from sqlalchemy import Select, func, select
from sqlalchemy.orm import Session

from .. import clock
from ..db.models import Account, AccountKind, LedgerKind, Participant, ParticipantStatus, SyncState, Violation
from . import audit, ledger
from .errors import NotFound, ServiceError

# Код вводят вручную, поэтому похожих символов (0 и O, 1 и I) в нем нет.
CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
CODE_LENGTH = 8
CODE_VALIDITY = timedelta(hours=24)
NAME_MAX = 32  # в байтах UTF-8, имя должно поместиться в QR-код получателя
MAX_AMOUNT = 10**15  # в копейках, защищает от опечаток и переполнения


def generate_code() -> str:
    """Создает случайный код регистрации."""
    return "".join(secrets.choice(CODE_ALPHABET) for _ in range(CODE_LENGTH))


def normalize_code(code: str) -> str:
    """Приводит введенный код к единому виду."""
    return "".join(ch for ch in code.upper() if ch not in " -")


def hash_code(code: str) -> bytes:
    """Возвращает хеш кода. Сам код в базе не хранится."""
    return hashlib.sha256(normalize_code(code).encode()).digest()


def check_amount(amount: int, *, allow_zero: bool = False) -> None:
    """Проверяет, что сумма допустима."""
    if not isinstance(amount, int) or amount < 0 or (amount == 0 and not allow_zero) or amount > MAX_AMOUNT:
        raise ServiceError("invalid_amount", "Сумма должна быть положительной и не больше 10 трлн ₽")


def lock_participants(query: Select) -> Select:
    """Блокирует строки участников от изменения другими операциями.

    FOR NO KEY UPDATE, в отличие от FOR UPDATE, не задерживает вставку строк,
    которые ссылаются на участника (транзакции, позиции клиринга). С FOR UPDATE
    одновременные синхронизации плательщика и получателя блокируют друг друга.
    """
    return query.with_for_update(key_share=True)


@dataclass
class CreatedParticipant:
    """Новый участник и его код регистрации."""

    participant: Participant
    registration_code: str


def create_participant(db: Session, admin_id: uuid.UUID | None, name: str, initial_deposit: int) -> CreatedParticipant:
    """Создает участника со счетом и начальной суммой, выдает код регистрации."""
    name = name.strip()
    if not name or len(name.encode()) > NAME_MAX:
        raise ServiceError("invalid_name", f"Имя должно занимать от 1 до {NAME_MAX} байт (около 16 русских букв)")
    check_amount(initial_deposit, allow_zero=True)
    code = generate_code()
    with db.begin():
        participant = Participant(
            name=name,
            status=ParticipantStatus.pending,
            registration_code_hash=hash_code(code),
            registration_code_expires=clock.now_dt() + CODE_VALIDITY,
        )
        db.add(participant)
        db.flush()
        account = Account(participant_id=participant.id, kind=AccountKind.participant, balance=0, reserved=0, cleared_paid=0)
        db.add(account)
        db.add(SyncState(participant_id=participant.id, last_entry_index=-1, last_entry_hash=bytes(32)))
        db.flush()
        if initial_deposit:
            ledger.apply(db, account, LedgerKind.deposit, initial_deposit, balance_delta=initial_deposit, admin_id=admin_id)
        audit.record(db, admin_id, "participant_created", participant_id=participant.id, name=name, initial_deposit=initial_deposit)
    return CreatedParticipant(participant, code)


def new_registration_code(db: Session, admin_id: uuid.UUID | None, participant_id: uuid.UUID) -> str:
    """Выдает новый код регистрации взамен прежнего. Возможно только до регистрации."""
    code = generate_code()
    with db.begin():
        participant = _get_for_update(db, participant_id)
        if participant.status != ParticipantStatus.pending:
            raise ServiceError("already_registered", "Участник уже зарегистрирован")
        participant.registration_code_hash = hash_code(code)
        participant.registration_code_expires = clock.now_dt() + CODE_VALIDITY
        audit.record(db, admin_id, "registration_code_issued", participant_id=participant_id)
    return code


def deposit(db: Session, admin_id: uuid.UUID | None, participant_id: uuid.UUID, amount: int) -> Account:
    """Зачисляет сумму на свободный остаток счета."""
    check_amount(amount)
    with db.begin():
        _get_for_update(db, participant_id)
        account = ledger.account_for_update(db, participant_id)
        ledger.apply(db, account, LedgerKind.deposit, amount, balance_delta=amount, admin_id=admin_id)
        audit.record(db, admin_id, "deposit", participant_id=participant_id, amount=amount, balance_after=account.balance)
    return account


def _get_for_update(db: Session, participant_id: uuid.UUID) -> Participant:
    participant = db.scalar(lock_participants(select(Participant).where(Participant.id == participant_id)))
    if participant is None:
        raise NotFound("participant_not_found", "Участник не найден")
    return participant


def suspend(db: Session, admin_id: uuid.UUID | None, participant_id: uuid.UUID, reason: str) -> Participant:
    """Приостанавливает участника, например если он потерял устройство.

    Новых сертификатов он не получает и резерв пополнить не может. Действующий сертификат
    перестанут принимать, когда закончится его срок. Синхронизировать журнал по-прежнему можно.
    """
    reason = reason.strip() or "Приостановлен администратором"
    with db.begin():
        participant = _get_for_update(db, participant_id)
        if participant.status != ParticipantStatus.active:
            raise ServiceError("not_active", "Приостановить можно только активного участника")
        participant.status = ParticipantStatus.suspended
        participant.status_reason = reason
        audit.record(db, admin_id, "participant_suspended", participant_id=participant_id, reason=reason)
    return participant


def resume(db: Session, admin_id: uuid.UUID | None, participant_id: uuid.UUID) -> Participant:
    """Снимает приостановку. Сертификат участник получит при следующей синхронизации."""
    with db.begin():
        participant = _get_for_update(db, participant_id)
        if participant.status != ParticipantStatus.suspended:
            raise ServiceError("not_suspended", "Участник не приостановлен")
        violations = db.scalar(select(func.count()).select_from(Violation).where(Violation.participant_id == participant_id))
        participant.status = ParticipantStatus.active
        participant.status_reason = None
        audit.record(db, admin_id, "participant_resumed", participant_id=participant_id, violations=violations)
    return participant
