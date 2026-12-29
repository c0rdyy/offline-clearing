"""Планировщик узла: клиринг по расписанию и удаление старых вызовов.

Работает отдельным процессом:

    python -m app.scheduler

Правила:

- Каждому времени запуска в расписании соответствует слот. За слот проводится не больше
  одного клиринга, даже если запущено два планировщика: это гарантирует уникальный индекс
  по scheduled_for.
- Если узел был выключен и пропустил несколько слотов, проводится один клиринг за последний
  из них. Он исполнит все накопленные транзакции.
- Если исполнять нечего, клиринг не создается.
- При сбое изменения отменяются, а попытка повторяется, но не больше MAX_ATTEMPTS раз за слот.
- Раз в час удаляются вызовы, срок которых истек больше суток назад.
"""

from __future__ import annotations

import logging
import signal
import threading
from dataclasses import dataclass, field
from datetime import datetime, timedelta, tzinfo

from sqlalchemy import delete
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session, sessionmaker

from . import clock
from .db import models as m
from .services import audit, clearing, node_settings

log = logging.getLogger("scheduler")

CHECK_SECONDS = 30
MAX_ATTEMPTS = 3
CHALLENGE_KEEP = timedelta(days=1)
CLEANUP_EVERY = timedelta(hours=1)


@dataclass
class TickResult:
    """Результат одной проверки расписания."""

    action: str  # off, no_slot, checked, ran, done, empty, failed, gave_up
    slot: datetime | None = None
    run_id: int | None = None
    error: str | None = None
    challenges_deleted: int | None = None


@dataclass
class Scheduler:
    """Проверяет расписание и запускает клиринг, когда наступает его время."""

    session_factory: sessionmaker[Session]
    tz: tzinfo
    checked_slot: datetime | None = None  # последний слот, который больше не нужно проверять
    attempts: dict[datetime, int] = field(default_factory=dict)
    last_cleanup: datetime | None = None

    def tick(self, now: datetime | None = None) -> TickResult:
        """Выполняет одну проверку: клиринг, если он нужен, и удаление старых вызовов."""
        now = now or clock.now_dt()
        deleted = self._cleanup(now)
        result = self._clearing(now)
        result.challenges_deleted = deleted
        return result

    # --- Клиринг -----------------------------------------------------------

    def _clearing(self, now: datetime) -> TickResult:
        with self.session_factory() as db:
            schedule = node_settings.clearing_schedule(db)
            db.rollback()
        if schedule.kind == "off":
            return TickResult("off")
        slot = schedule.last_slot(now, self.tz)
        if slot is None:
            return TickResult("no_slot")
        if slot == self.checked_slot:
            return TickResult("checked", slot)

        attempt = self.attempts.get(slot, 0) + 1
        try:
            with self.session_factory() as db:
                outcome, run = clearing.run_scheduled(db, slot)
        except IntegrityError:
            # Другой планировщик уже провел клиринг за этот слот.
            self._settle(slot)
            return TickResult("done", slot)
        except Exception as exc:  # noqa: BLE001 — любой сбой записывается
            return self._failed(slot, attempt, exc)

        self._settle(slot)
        if outcome == "ran":
            log.info("клиринг по расписанию за %s: сеанс %s", slot.isoformat(), run.id)
        return TickResult(outcome, slot, run.id if run else None)

    def _settle(self, slot: datetime) -> None:
        """Отмечает, что слот обработан."""
        self.checked_slot = slot
        self.attempts = {s: n for s, n in self.attempts.items() if s > slot}

    def _failed(self, slot: datetime, attempt: int, exc: Exception) -> TickResult:
        """Записывает сбой в журнал действий и решает, нужна ли еще одна попытка."""
        error = f"{type(exc).__name__}: {exc}"[:500]
        log.error("клиринг по расписанию за %s, попытка %s: %s", slot.isoformat(), attempt, error)
        self.attempts[slot] = attempt
        try:
            with self.session_factory() as db, db.begin():
                audit.record(db, None, "clearing_failed", trigger="scheduled", slot=slot.isoformat(),
                             attempt=attempt, error=error)
        except Exception:  # noqa: BLE001 — если база недоступна, попытка все равно засчитывается
            log.exception("не удалось записать clearing_failed")
        if attempt >= MAX_ATTEMPTS:
            self._settle(slot)
            log.error("слот %s пропущен после %s попыток", slot.isoformat(), attempt)
            return TickResult("gave_up", slot, error=error)
        return TickResult("failed", slot, error=error)

    # --- Очистка вызовов ------------------------------------------------------

    def _cleanup(self, now: datetime) -> int | None:
        """Удаляет старые вызовы не чаще раза в час. Возвращает число удаленных."""
        if self.last_cleanup is not None and now - self.last_cleanup < CLEANUP_EVERY:
            return None
        try:
            with self.session_factory() as db, db.begin():
                deleted = db.execute(
                    delete(m.Challenge).where(m.Challenge.expires_at < now - CHALLENGE_KEEP)
                ).rowcount
        except Exception:  # noqa: BLE001 — ошибка очистки не должна мешать клирингу
            log.exception("очистка вызовов не удалась")
            return None
        self.last_cleanup = now
        if deleted:
            log.info("удалено старых вызовов: %s", deleted)
        return deleted


def run_forever(scheduler: Scheduler, stop: threading.Event, every: float = CHECK_SECONDS) -> None:
    """Проверяет расписание через равные промежутки, пока не получит сигнал остановки."""
    while not stop.is_set():
        try:
            scheduler.tick()
        except Exception:  # noqa: BLE001 — одна неудачная проверка не должна останавливать процесс
            log.exception("проверка расписания не удалась")
        stop.wait(every)


def main() -> int:
    from .config import database_url_from_env, node_timezone
    from .db.session import make_engine, make_session_factory

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    tz = node_timezone()
    scheduler = Scheduler(make_session_factory(make_engine(database_url_from_env())), tz)
    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    log.info("планировщик запущен, часовой пояс %s, проверка раз в %s с", tz, CHECK_SECONDS)
    run_forever(scheduler, stop)
    log.info("планировщик остановлен")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
