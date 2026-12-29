"""Регистрация участника по одноразовому коду (US-1, docs/07_Архитектура.md, раздел 6)."""

from __future__ import annotations

from dataclasses import dataclass

from cryptography.hazmat.primitives.asymmetric import ec
from sqlalchemy import or_, select
from sqlalchemy.orm import Session

from protocol import crypto

from .. import clock
from ..formatting import money
from ..db.models import Account, Certificate, LedgerKind, Participant, ParticipantStatus
from . import certificates, ledger
from .errors import Conflict, Forbidden, NotFound, ServiceError
from .participants import check_amount, hash_code, lock_participants


@dataclass
class Registered:
    participant: Participant
    account: Account
    certificate: Certificate


def check_sync_key_format(sync_public_key: bytes, public_key: bytes) -> None:
    """Ключ синхронизации: точка P-256 без сжатия, не совпадает с ключом платежей."""
    try:
        crypto.load_public_key(sync_public_key)
    except crypto.CryptoError as exc:
        raise ServiceError("invalid_sync_public_key", "Ключ синхронизации имеет неверный формат") from exc
    if sync_public_key == public_key:
        raise ServiceError("sync_key_same_as_payment", "Ключ синхронизации должен отличаться от ключа платежей")


def key_taken(db: Session, key: bytes, *, except_participant=None) -> bool:
    """Ключ уже есть у какого-либо участника: как ключ платежей или как ключ синхронизации."""
    query = select(Participant.id).where(or_(Participant.public_key == key, Participant.sync_public_key == key))
    if except_participant is not None:
        query = query.where(Participant.id != except_participant)
    return db.scalar(query.limit(1)) is not None


def register(
    db: Session, node_key: ec.EllipticCurvePrivateKey, *, code: str, public_key: bytes, reserve_amount: int,
    sync_public_key: bytes | None = None,
) -> Registered:
    """Проверить код, перевести сумму в резерв, выдать сертификат, сделать участника активным.

    Подпись вызова (владение ключом платежей и ключом синхронизации, если он
    передан) проверяется до вызова этой функции.
    """
    try:
        crypto.load_public_key(public_key)
    except crypto.CryptoError as exc:
        raise ServiceError("invalid_public_key", "Открытый ключ имеет неверный формат") from exc
    if sync_public_key is not None:
        check_sync_key_format(sync_public_key, public_key)
    check_amount(reserve_amount)

    with db.begin():
        participant = db.scalar(
            select(Participant).where(Participant.registration_code_hash == hash_code(code)).with_for_update()
        )
        if participant is None or participant.status != ParticipantStatus.pending:
            raise NotFound("invalid_code", "Код регистрации неверен или уже использован")
        if participant.registration_code_expires <= clock.now_dt():
            raise ServiceError("code_expired", "Срок кода регистрации истек, обратитесь к оператору за новым",
                               status_code=410)
        if key_taken(db, public_key):
            raise Conflict("key_in_use", "Этот ключ уже зарегистрирован")
        if sync_public_key is not None and key_taken(db, sync_public_key):
            raise Conflict("sync_key_in_use", "Этот ключ синхронизации уже зарегистрирован")

        account = ledger.account_for_update(db, participant.id)
        if account.balance < reserve_amount:
            raise Conflict("insufficient_funds",
                           f"На счете недостаточно средств для резерва: доступно {money(account.balance)}",
                           available=account.balance)
        ledger.apply(db, account, LedgerKind.reserve, reserve_amount,
                     balance_delta=-reserve_amount, reserved_delta=reserve_amount)

        participant.public_key = public_key
        participant.sync_public_key = sync_public_key
        participant.status = ParticipantStatus.active
        participant.registration_code_hash = None
        participant.registration_code_expires = None
        db.flush()
        cert = certificates.issue(db, node_key, participant, account)
    return Registered(participant, account, cert)


def bind_sync_key(db: Session, participant_id, sync_public_key: bytes) -> Participant:
    """Привязать или заменить ключ синхронизации зарегистрированного участника (docs/10, раздел 2).

    Подписи ключом платежей и новым ключом синхронизации проверяются до вызова.
    Приостановленному участнику привязка тоже разрешена: ключ синхронизации
    не дает тратить деньги, а синхронизация нужна, чтобы сдать журнал.
    """
    with db.begin():
        participant = db.scalar(lock_participants(select(Participant).where(Participant.id == participant_id)))
        if participant is None:
            raise NotFound("participant_not_found", "Участник не найден")
        if participant.public_key is None:
            raise Forbidden("not_registered", "Участник еще не зарегистрирован")
        check_sync_key_format(sync_public_key, participant.public_key)
        if key_taken(db, sync_public_key, except_participant=participant.id):
            raise Conflict("sync_key_in_use", "Этот ключ синхронизации уже зарегистрирован")
        participant.sync_public_key = sync_public_key
    return participant
