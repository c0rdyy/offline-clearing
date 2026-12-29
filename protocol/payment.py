"""Создание платежа плательщиком (docs/02_Протокол.md, п. 4.1).

Вызывающий код должен записать полученную транзакцию в журнал до показа QR-кода.
"""

from __future__ import annotations

import uuid

from cryptography.hazmat.primitives.asymmetric import ec

from . import crypto
from .formats import ZERO_HASH, Certificate, Transaction


class PaymentError(Exception):
    """Причина, по которой платеж нельзя создать. Возникает до подписи."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


def available_limit(cert: Certificate, last_tx: Transaction | None) -> int:
    """Возвращает остаток, доступный для оплаты без сети."""
    cumulative = last_tx.cumulative if last_tx else 0
    return max(cert.spend_cap - cumulative, 0)


def create_payment(
    key: ec.EllipticCurvePrivateKey,
    cert: Certificate,
    last_tx: Transaction | None,
    *,
    payee_id: uuid.UUID,
    amount: int,
    now: int,
    tx_id: uuid.UUID | None = None,
    deterministic: bool = False,
) -> Transaction:
    """Проверяет условия платежа и подписывает новую транзакцию.

    last_tx содержит последний платеж этого плательщика под любым сертификатом. Если платежей
    еще не было, передается None.
    """
    if crypto.public_key_bytes(key) != cert.public_key:
        raise PaymentError("wrong_key", "Ключ устройства не совпадает с ключом сертификата")
    if last_tx is not None and last_tx.payer_id != cert.participant_id:
        raise PaymentError("wrong_history", "Предыдущая транзакция принадлежит другому участнику")
    if not isinstance(amount, int) or amount <= 0:
        raise PaymentError("invalid_amount", "Сумма должна быть больше нуля")
    if now < cert.valid_from:
        raise PaymentError("certificate_not_yet_valid", "Срок действия сертификата еще не наступил")
    if now > cert.valid_until:
        raise PaymentError("certificate_expired", "Сертификат истек, выполните синхронизацию")

    if last_tx is None:
        seq, prev_hash, cumulative = 1, ZERO_HASH, amount
    else:
        seq = last_tx.seq + 1
        prev_hash = last_tx.tx_hash
        cumulative = last_tx.cumulative + amount
    if cumulative > cert.spend_cap:
        raise PaymentError("limit_exceeded", "Сумма превышает остаток лимита")

    tx = Transaction(
        tx_id=tx_id or uuid.uuid4(),
        payer_id=cert.participant_id,
        payee_id=payee_id,
        amount=amount,
        seq=seq,
        cumulative=cumulative,
        prev_hash=prev_hash,
        created_at=now,
        cert_serial=cert.serial,
    )
    return tx.with_signature(crypto.sign(key, tx.body(), deterministic=deterministic))
