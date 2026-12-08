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


def set_cert_validity_days(db: Session, admin_id, days: int) -> None:
    """Срок действия сертификатов, выдаваемых при синхронизации (US-13). Уже выданные не меняются."""
    from . import audit
    from .errors import ServiceError

    if not isinstance(days, int) or not 1 <= days <= MAX_VALIDITY_DAYS:
        raise ServiceError("invalid_days", f"Срок действия должен быть от 1 до {MAX_VALIDITY_DAYS} суток")
    with db.begin():
        setting = db.get(Setting, CERT_VALIDITY_DAYS, with_for_update=True)
        old = int(setting.value) if setting else None
        if setting is None:
            db.add(Setting(key=CERT_VALIDITY_DAYS, value=str(days)))
        else:
            setting.value = str(days)
        audit.record(db, admin_id, "settings_changed", key=CERT_VALIDITY_DAYS, old=old, new=days)
