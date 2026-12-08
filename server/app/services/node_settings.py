"""Настройки узла в таблице settings (US-13)."""

from __future__ import annotations

from sqlalchemy.orm import Session

from protocol.certificates import DEFAULT_VALIDITY_DAYS

from ..db.models import Setting

CERT_VALIDITY_DAYS = "cert_validity_days"
MAX_VALIDITY_DAYS = 90


def cert_validity_days(db: Session) -> int:
    setting = db.get(Setting, CERT_VALIDITY_DAYS)
    return int(setting.value) if setting else DEFAULT_VALIDITY_DAYS
