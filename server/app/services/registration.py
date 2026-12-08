"""Регистрация участника по одноразовому коду (US-1, docs/07_Архитектура.md, раздел 6)."""

from __future__ import annotations

from dataclasses import dataclass

from cryptography.hazmat.primitives.asymmetric import ec
from sqlalchemy import select
from sqlalchemy.orm import Session

from protocol import crypto

from .. import clock
from ..formatting import money
from ..db.models import Account, Certificate, LedgerKind, Participant, ParticipantStatus
from . import certificates, ledger
from .errors import Conflict, NotFound, ServiceError
from .participants import check_amount, hash_code


@dataclass
class Registered:
    participant: Participant
    account: Account
    certificate: Certificate


def register(
    db: Session, node_key: ec.EllipticCurvePrivateKey, *, code: str, public_key: bytes, reserve_amount: int
) -> Registered:
    """Проверить код, перевести сумму в резерв, выдать сертификат, сделать участника активным.

    Подпись вызова (владение ключом) проверяется до вызова этой функции.
    """
    try:
        crypto.load_public_key(public_key)
    except crypto.CryptoError as exc:
        raise ServiceError("invalid_public_key", "Открытый ключ имеет неверный формат") from exc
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
        if db.scalar(select(Participant.id).where(Participant.public_key == public_key)):
            raise Conflict("key_in_use", "Этот ключ уже зарегистрирован")

        account = ledger.account_for_update(db, participant.id)
        if account.balance < reserve_amount:
            raise Conflict("insufficient_funds",
                           f"На счете недостаточно средств для резерва: доступно {money(account.balance)}",
                           available=account.balance)
        ledger.apply(db, account, LedgerKind.reserve, reserve_amount,
                     balance_delta=-reserve_amount, reserved_delta=reserve_amount)

        participant.public_key = public_key
        participant.status = ParticipantStatus.active
        participant.registration_code_hash = None
        participant.registration_code_expires = None
        db.flush()
        cert = certificates.issue(db, node_key, participant, account)
    return Registered(participant, account, cert)
