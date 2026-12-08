"""Журнал действий администратора (T-9, угроза У15)."""

from __future__ import annotations

import uuid

from sqlalchemy.orm import Session

from ..db.models import AdminAuditLog


def record(db: Session, admin_id: uuid.UUID | None, action: str, **details) -> None:
    """Добавить запись в журнал. Вызывается внутри транзакции самой операции,
    поэтому запись появляется только вместе с ее результатом."""
    db.add(AdminAuditLog(admin_id=admin_id, action=action, details=_jsonable(details)))


def _jsonable(value):
    if isinstance(value, dict):
        return {k: _jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_jsonable(v) for v in value]
    if isinstance(value, uuid.UUID):
        return str(value)
    if isinstance(value, bytes):
        return value.hex()
    return value
