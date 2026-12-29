"""Выпуск и проверка сертификатов участников (docs/02_Протокол.md, разделы 2.1 и 3)."""

from __future__ import annotations

import uuid

from cryptography.hazmat.primitives.asymmetric import ec

from . import crypto
from .formats import Certificate, FormatError

DEFAULT_VALIDITY_DAYS = 7
DAY = 24 * 60 * 60


def compute_spend_cap(cleared_paid: int, reserved: int) -> int:
    """Вычисляет предел трат для сертификата.

    Предел равен сумме уже исполненных платежей участника и его текущего резерва.
    """
    if cleared_paid < 0 or reserved < 0:
        raise ValueError("суммы не могут быть отрицательными")
    return cleared_paid + reserved


def issue_certificate(
    node_key: ec.EllipticCurvePrivateKey,
    *,
    serial: int,
    participant_id: uuid.UUID,
    public_key: bytes,
    spend_cap: int,
    valid_from: int,
    validity_days: int = DEFAULT_VALIDITY_DAYS,
    valid_until: int | None = None,
    deterministic: bool = False,
) -> Certificate:
    """Выпускает сертификат участника и подписывает его ключом узла."""
    crypto.load_public_key(public_key)  # проверяем, что это ключ на кривой P-256
    if valid_until is None:
        if validity_days <= 0:
            raise ValueError("срок действия должен быть положительным")
        valid_until = valid_from + validity_days * DAY
    if valid_until <= valid_from:
        raise ValueError("valid_until должно быть позже valid_from")
    cert = Certificate(
        serial=serial,
        participant_id=participant_id,
        public_key=public_key,
        spend_cap=spend_cap,
        valid_from=valid_from,
        valid_until=valid_until,
    )
    body = cert.body()  # заодно проверяет значения полей
    return cert.with_signature(crypto.sign(node_key, body, deterministic=deterministic))


def certificate_signature_valid(cert: Certificate, node_public_key: bytes) -> bool:
    """Проверяет подпись узла на сертификате."""
    try:
        body = cert.body()
    except FormatError:
        return False
    return crypto.verify(node_public_key, body, cert.signature)
