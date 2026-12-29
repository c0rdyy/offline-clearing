"""Текущее время узла. Тесты подменяют его, чтобы проверять сроки действия."""

from __future__ import annotations

import time
from datetime import datetime, timezone


def now_ts() -> int:
    """Возвращает текущее время в секундах Unix."""
    return int(time.time())


def to_dt(ts: int) -> datetime:
    """Переводит секунды Unix в дату и время UTC."""
    return datetime.fromtimestamp(ts, tz=timezone.utc)


def to_ts(dt: datetime) -> int:
    """Переводит дату и время в секунды Unix."""
    return int(dt.timestamp())


def now_dt() -> datetime:
    """Возвращает текущее время как datetime в UTC."""
    return to_dt(now_ts())
