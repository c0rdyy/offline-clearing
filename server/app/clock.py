"""Текущее время узла. В тестах подменяется, чтобы проверять сроки действия."""

from __future__ import annotations

import time
from datetime import datetime, timezone


def now_ts() -> int:
    return int(time.time())


def to_dt(ts: int) -> datetime:
    return datetime.fromtimestamp(ts, tz=timezone.utc)


def to_ts(dt: datetime) -> int:
    return int(dt.timestamp())


def now_dt() -> datetime:
    return to_dt(now_ts())
