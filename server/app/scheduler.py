"""Планировщик узла: клиринг по расписанию и очистка вызовов (docs/10, пп. 4.1–4.3, В5, В8).

Запускается отдельным процессом (контейнер scheduler, этап E4):

    python -m app.scheduler

Раз в CHECK_SECONDS секунд вызывается tick(now). Вся логика в tick, поэтому
тесты вызывают его с поддельным временем.

Правила:
- слот — время, на которое назначен запуск по расписанию (Schedule.last_slot);
- за слот проводится не больше одного сеанса: перед запуском узел ищет сеанс
  с этим scheduled_for, а уникальный индекс не даст создать второй, даже если
  планировщиков два;
- если узел пропустил несколько слотов, берется только последний: один сеанс
  исполнит все накопленные транзакции;
- если исполнять нечего, сеанс не создается (В5); проверенный слот запоминается
  в памяти, после перезапуска тот же слот проверяется еще раз, это безвредно;
- при сбое транзакция сеанса откатывается, в журнал действий пишется
  clearing_failed, попытка повторяется на следующих проверках, не больше
  MAX_ATTEMPTS раз за слот;
- раз в час удаляются вызовы, срок которых истек больше суток назад (В8).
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
    """Что сделала проверка: для журнала процесса и для тестов."""

    action: str  # off, no_slot, checked, ran, done, empty, failed, gave_up
    slot: datetime | None = None
    run_id: int | None = None
    error: str | None = None
    challenges_deleted: int | None = None


@dataclass
class Scheduler:
    session_factory: sessionmaker[Session]
    tz: tzinfo
    checked_slot: datetime | None = None  # последний слот, с которым все решено
    attempts: dict[datetime, int] = field(default_factory=dict)
    last_cleanup: datetime | None = None

    def tick(self, now: datetime | None = None) -> TickResult:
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
            # Второй планировщик успел создать сеанс за этот слот.
            self._settle(slot)
            return TickResult("done", slot)
        except Exception as exc:  # noqa: BLE001 — любой сбой сеанса записывается и повторяется
            return self._failed(slot, attempt, exc)

        self._settle(slot)
        if outcome == "ran":
            log.info("клиринг по расписанию за %s: сеанс %s", slot.isoformat(), run.id)
        return TickResult(outcome, slot, run.id if run else None)

    def _settle(self, slot: datetime) -> None:
        self.checked_slot = slot
        self.attempts = {s: n for s, n in self.attempts.items() if s > slot}

    def _failed(self, slot: datetime, attempt: int, exc: Exception) -> TickResult:
        error = f"{type(exc).__name__}: {exc}"[:500]
        log.error("клиринг по расписанию за %s, попытка %s: %s", slot.isoformat(), attempt, error)
        self.attempts[slot] = attempt
        try:
            with self.session_factory() as db, db.begin():
                audit.record(db, None, "clearing_failed", trigger="scheduled", slot=slot.isoformat(),
                             attempt=attempt, error=error)
        except Exception:  # noqa: BLE001 — база недоступна: попытка все равно засчитана
            log.exception("не удалось записать clearing_failed")
        if attempt >= MAX_ATTEMPTS:
            self._settle(slot)
            log.error("слот %s пропущен после %s попыток", slot.isoformat(), attempt)
            return TickResult("gave_up", slot, error=error)
        return TickResult("failed", slot, error=error)

    # --- Очистка вызовов ------------------------------------------------------

    def _cleanup(self, now: datetime) -> int | None:
        if self.last_cleanup is not None and now - self.last_cleanup < CLEANUP_EVERY:
            return None
        try:
            with self.session_factory() as db, db.begin():
                deleted = db.execute(
                    delete(m.Challenge).where(m.Challenge.expires_at < now - CHALLENGE_KEEP)
                ).rowcount
        except Exception:  # noqa: BLE001 — очистка не должна мешать клирингу
            log.exception("очистка вызовов не удалась")
            return None
        self.last_cleanup = now
        if deleted:
            log.info("удалено старых вызовов: %s", deleted)
        return deleted


def run_forever(scheduler: Scheduler, stop: threading.Event, every: float = CHECK_SECONDS) -> None:
    while not stop.is_set():
        try:
            scheduler.tick()
        except Exception:  # noqa: BLE001 — процесс не должен падать из-за одной проверки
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
