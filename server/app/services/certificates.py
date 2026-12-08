"""Выдача сертификатов участникам (docs/02_Протокол.md, разделы 2.1 и 3)."""

from __future__ import annotations

from cryptography.hazmat.primitives.asymmetric import ec
from sqlalchemy import select
from sqlalchemy.orm import Session

from protocol.certificates import compute_spend_cap, issue_certificate

from .. import clock
from ..db.models import Account, Certificate, Participant, certificate_serial_seq
from . import node_settings


def issue(db: Session, node_key: ec.EllipticCurvePrivateKey, participant: Participant, account: Account) -> Certificate:
    """Выдать сертификат с пределом cleared_paid + reserved и сроком из настроек.

    Вызывается внутри транзакции, где счет участника уже заблокирован.
    """
    now = clock.now_ts()
    serial = db.scalar(select(certificate_serial_seq.next_value()))
    cert = issue_certificate(
        node_key,
        serial=serial,
        participant_id=participant.id,
        public_key=participant.public_key,
        spend_cap=compute_spend_cap(account.cleared_paid, account.reserved),
        valid_from=now,
        validity_days=node_settings.cert_validity_days(db),
    )
    row = Certificate(
        serial=cert.serial,
        participant_id=participant.id,
        spend_cap=cert.spend_cap,
        valid_from=clock.to_dt(cert.valid_from),
        valid_until=clock.to_dt(cert.valid_until),
        raw=cert.to_bytes(),
    )
    db.add(row)
    db.flush()
    return row
