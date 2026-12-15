"""E3: клиринг по расписанию и очистка вызовов (docs/10, пп. 4.2–4.3, В4, В5, В8).

Планировщик проверяется вызовами tick с поддельным временем: слоты интервала
и времени суток, часовой пояс, повторная проверка, два планировщика сразу,
пустой слот, простой узла, ручной запуск между слотами, сбой и повтор.
"""

import threading
from datetime import datetime, time, timedelta, timezone
from zoneinfo import ZoneInfo

import pytest
from sqlalchemy import func, select

from app import clock as clock_module
from app.config import ConfigError, node_timezone
from app.db import models as m
from app.scheduler import MAX_ATTEMPTS, Scheduler
from app.services import clearing, node_settings
from app.services.errors import ServiceError
from conftest import T0
from helpers import registered_device

MSK = ZoneInfo("Europe/Moscow")
UTC = timezone.utc
DAY = clock_module.to_dt(T0).astimezone(MSK).date() + timedelta(days=1)


def msk(hhmm: str, day: int = 0) -> datetime:
    """Время узла (Москва) в день DAY + day, как datetime UTC."""
    return datetime.combine(DAY + timedelta(days=day), time.fromisoformat(hhmm), tzinfo=MSK).astimezone(UTC)


def at(clock, moment: datetime) -> datetime:
    clock.now = int(moment.timestamp())
    return moment


def set_schedule(app, text: str):
    with app.state.session_factory() as session:
        return node_settings.set_clearing_schedule(session, None, text)


def runs(db) -> list[m.ClearingRun]:
    db.expire_all()
    return db.scalars(select(m.ClearingRun).order_by(m.ClearingRun.id)).all()


def uncleared(db) -> int:
    return db.scalar(select(func.count()).select_from(m.Transaction).where(m.Transaction.cleared_run_id.is_(None)))


def audit_actions(db, action: str) -> list[m.AdminAuditLog]:
    db.expire_all()
    return db.scalars(select(m.AdminAuditLog).where(m.AdminAuditLog.action == action)
                      .order_by(m.AdminAuditLog.id)).all()


@pytest.fixture
def pair(app, client, clock):
    return registered_device(app, client, "A"), registered_device(app, client, "B")


@pytest.fixture
def scheduler(app):
    return Scheduler(app.state.session_factory, MSK)


def payment(client, clock, pair, amount: int = 1_000) -> None:
    """A платит B без сети, B синхронизируется: на узле одна неисполненная транзакция."""
    a, b = pair
    tx = a.pay(b, amount, clock.now)
    b.receive(tx, a, clock.now)
    assert b.sync(client).json()["stored"] == 1


# --- Настройка расписания -------------------------------------------------------

@pytest.mark.parametrize("text, expected", [
    ("off", "off"),
    ("every:5", "every:5"),
    ("every:1440", "every:1440"),
    (" EVERY:30 ", "every:30"),
    ("daily:15:00,03:00", "daily:03:00,15:00"),
    ("daily:03:00,03:00", "daily:03:00"),
])
def test_parse_schedule(text, expected):
    assert node_settings.parse_schedule(text).text == expected


@pytest.mark.parametrize("text", [
    "", "on", "every:4", "every:1441", "every:0", "every:-5", "every:5.5", "every:", "daily:", "daily:24:00",
    "daily:3:00", "daily:03:60", "daily:03:00,", "daily:03-00", "weekly:03:00",
])
def test_invalid_schedule_rejected(app, db, text):
    with pytest.raises(ServiceError) as exc:
        node_settings.parse_schedule(text)
    assert exc.value.code == "invalid_schedule"
    with pytest.raises(ServiceError):
        set_schedule(app, text)
    assert db.get(m.Setting, node_settings.CLEARING_SCHEDULE) is None


def test_schedule_off_by_default_and_audited(app, db):
    assert node_settings.clearing_schedule(db).kind == "off"
    db.rollback()
    set_schedule(app, "every:5")
    set_schedule(app, "daily:03:00")
    assert node_settings.clearing_schedule(db).human == "ежедневно в 03:00"
    changes = [e.details for e in audit_actions(db, "settings_changed")]
    assert changes == [
        {"key": "clearing_schedule", "old": None, "new": "every:5"},
        {"key": "clearing_schedule", "old": "every:5", "new": "daily:03:00"},
    ]


def test_too_many_daily_times():
    times = ",".join(f"{h:02d}:30" for h in range(24))
    assert len(node_settings.parse_schedule("daily:" + times).times) == 24
    with pytest.raises(ServiceError):
        node_settings.parse_schedule("daily:" + times + ",00:00")


# --- Слоты ------------------------------------------------------------------------

def test_interval_slots():
    every30 = node_settings.parse_schedule("every:30")
    assert every30.last_slot(msk("12:47"), MSK) == msk("12:30")
    assert every30.next_slot(msk("12:47"), MSK) == msk("13:00")
    assert every30.last_slot(msk("13:00"), MSK) == msk("13:00")  # слот наступил ровно сейчас
    assert every30.next_slot(msk("13:00"), MSK) == msk("13:30")


def test_interval_restarts_at_midnight():
    """Интервал, не делящий сутки, отсчитывается заново от полуночи: 23:55, затем 00:00."""
    every7 = node_settings.parse_schedule("every:7")
    assert every7.last_slot(msk("23:58"), MSK) == msk("23:55")
    assert every7.next_slot(msk("23:58"), MSK) == msk("00:00", day=1)
    assert every7.last_slot(msk("00:03", day=1), MSK) == msk("00:00", day=1)


def test_daily_slots():
    daily = node_settings.parse_schedule("daily:03:00,15:00")
    assert daily.last_slot(msk("02:00"), MSK) == msk("15:00", day=-1)
    assert daily.next_slot(msk("02:00"), MSK) == msk("03:00")
    assert daily.last_slot(msk("16:00"), MSK) == msk("15:00")
    assert daily.next_slot(msk("16:00"), MSK) == msk("03:00", day=1)


def test_off_has_no_slots():
    off = node_settings.parse_schedule("off")
    assert off.last_slot(msk("12:00"), MSK) is None and off.next_slot(msk("12:00"), MSK) is None


def test_slots_follow_node_timezone():
    """03:00 по Москве — 00:00 UTC; тот же текст расписания во Владивостоке — 17:00 UTC накануне."""
    daily = node_settings.parse_schedule("daily:03:00")
    assert daily.last_slot(msk("12:00"), MSK).astimezone(UTC).time() == time(0, 0)
    assert daily.last_slot(msk("12:00"), ZoneInfo("Asia/Vladivostok")).astimezone(UTC).time() == time(17, 0)
    assert daily.last_slot(msk("12:00"), UTC) == msk("06:00")


def test_node_timezone(monkeypatch):
    monkeypatch.delenv("NODE_TZ", raising=False)
    assert node_timezone() == MSK
    monkeypatch.setenv("NODE_TZ", "Asia/Vladivostok")
    assert node_timezone() == ZoneInfo("Asia/Vladivostok")
    monkeypatch.setenv("NODE_TZ", "Mars/Olympus")
    with pytest.raises(ConfigError):
        node_timezone()


# --- Запуск по расписанию -----------------------------------------------------------

def test_off_does_nothing(app, client, clock, db, pair, scheduler):
    at(clock, msk("12:00"))
    payment(client, clock, pair)
    assert scheduler.tick().action == "off"
    assert runs(db) == [] and uncleared(db) == 1


def test_scheduled_run(app, client, clock, db, pair, scheduler):
    set_schedule(app, "every:30")
    at(clock, msk("12:10"))
    payment(client, clock, pair)
    at(clock, msk("12:30:20"))
    result = scheduler.tick()
    assert (result.action, result.slot) == ("ran", msk("12:30"))
    [run] = runs(db)
    assert (run.trigger, run.scheduled_for, run.started_by, run.status) == \
        (m.ClearingTrigger.scheduled, msk("12:30"), None, "finished")
    assert run.tx_count == 1 and uncleared(db) == 0
    [record] = audit_actions(db, "clearing_run")
    assert record.admin_id is None
    assert record.details["trigger"] == "scheduled" and record.details["run_id"] == run.id


def test_repeated_tick_same_slot(app, client, clock, db, pair, scheduler):
    """Повторная проверка того же слота и перезапуск планировщика не создают второй сеанс."""
    set_schedule(app, "every:30")
    at(clock, msk("12:10"))
    payment(client, clock, pair)
    at(clock, msk("12:30:10"))
    assert scheduler.tick().action == "ran"
    payment(client, clock, pair)  # пришло после сеанса: ждет следующего слота
    at(clock, msk("12:30:40"))
    assert scheduler.tick().action == "checked"
    restarted = Scheduler(app.state.session_factory, MSK)
    assert restarted.tick().action == "done"
    assert len(runs(db)) == 1 and uncleared(db) == 1
    at(clock, msk("13:00:05"))
    assert scheduler.tick().action == "ran"
    assert [r.scheduled_for for r in runs(db)] == [msk("12:30"), msk("13:00")] and uncleared(db) == 0


def test_two_schedulers_at_once(app, client, clock, db, pair):
    """Два планировщика проверяют один слот одновременно: сеанс один."""
    set_schedule(app, "every:5")
    at(clock, msk("12:01"))
    payment(client, clock, pair)
    at(clock, msk("12:05:01"))
    schedulers = [Scheduler(app.state.session_factory, MSK) for _ in range(4)]
    barrier = threading.Barrier(len(schedulers))
    results = []

    def work(s):
        barrier.wait()
        results.append(s.tick().action)

    threads = [threading.Thread(target=work, args=(s,)) for s in schedulers]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert sorted(results) == ["done"] * 3 + ["ran"]
    assert len(runs(db)) == 1


def test_slot_before_enabling_is_not_missed(app, client, clock, db, pair, scheduler):
    """Расписание включили в 12:01: слот 12:00 прошел до включения, первый сеанс в 12:05."""
    at(clock, msk("11:50"))
    payment(client, clock, pair)
    at(clock, msk("12:01"))
    set_schedule(app, "every:5")
    assert scheduler.tick().action == "no_slot"
    assert runs(db) == []
    at(clock, msk("12:05:01"))
    result = scheduler.tick()
    assert (result.action, result.slot) == ("ran", msk("12:05"))


def test_empty_slot_creates_no_run(app, client, clock, db, pair, scheduler):
    set_schedule(app, "every:5")
    at(clock, msk("12:05:02"))
    assert scheduler.tick().action == "empty"
    payment(client, clock, pair)
    at(clock, msk("12:06"))
    assert scheduler.tick().action == "checked"  # слот 12:05 уже проверен
    assert runs(db) == []
    at(clock, msk("12:10:03"))
    assert scheduler.tick().action == "ran"
    [run] = runs(db)
    assert run.scheduled_for == msk("12:10")


def test_one_run_after_downtime(app, client, clock, db, pair, scheduler):
    """Узел простоял час: за пропущенные слоты проводится один сеанс, за последний."""
    set_schedule(app, "every:5")
    at(clock, msk("12:01"))
    payment(client, clock, pair)
    at(clock, msk("12:20"))
    payment(client, clock, pair)
    at(clock, msk("13:17"))
    result = scheduler.tick()
    assert (result.action, result.slot) == ("ran", msk("13:15"))
    [run] = runs(db)
    assert run.tx_count == 2


def test_daily_run_after_downtime(app, client, clock, db, pair, scheduler):
    """Ежедневный клиринг в 03:00, узел включили в 09:40: сеанс за слот 03:00 проходит сразу."""
    set_schedule(app, "daily:03:00")
    at(clock, msk("23:00", day=-1))
    payment(client, clock, pair)
    at(clock, msk("09:40"))
    result = scheduler.tick()
    assert (result.action, result.slot) == ("ran", msk("03:00"))
    assert runs(db)[0].started_at == msk("09:40")


def test_manual_run_between_slots(app, client, clock, db, pair, scheduler):
    """Ручной запуск между слотами разрешен; следующий слот исполняет только новое."""
    set_schedule(app, "every:30")
    at(clock, msk("12:10"))
    payment(client, clock, pair)
    at(clock, msk("12:30:01"))
    assert scheduler.tick().action == "ran"
    at(clock, msk("12:40"))
    payment(client, clock, pair)
    with app.state.session_factory() as session:
        manual = clearing.run_clearing(session, None)
    assert manual.trigger == m.ClearingTrigger.manual and manual.scheduled_for is None
    at(clock, msk("13:00:01"))
    assert scheduler.tick().action == "empty"
    at(clock, msk("13:10"))
    payment(client, clock, pair)
    at(clock, msk("13:30:01"))
    assert scheduler.tick().action == "ran"
    assert [(r.trigger.value, r.tx_count) for r in runs(db)] == [("scheduled", 1), ("manual", 1), ("scheduled", 1)]


def test_failure_then_retry(app, client, clock, db, pair, scheduler, monkeypatch):
    """Сбой откатывает сеанс целиком, пишется clearing_failed, следующая проверка повторяет."""
    set_schedule(app, "every:5")
    at(clock, msk("12:01"))
    payment(client, clock, pair)
    failures = iter([True, True])
    real_positions = clearing._positions

    def flaky(*args):
        if next(failures, False):
            raise RuntimeError("сбой СУБД")
        return real_positions(*args)

    monkeypatch.setattr(clearing, "_positions", flaky)
    at(clock, msk("12:05:01"))
    first = scheduler.tick()
    assert (first.action, first.error) == ("failed", "RuntimeError: сбой СУБД")
    assert runs(db) == [] and uncleared(db) == 1
    at(clock, msk("12:05:31"))
    assert scheduler.tick().action == "failed"
    at(clock, msk("12:06:01"))
    assert scheduler.tick().action == "ran"
    [run] = runs(db)
    assert run.scheduled_for == msk("12:05") and uncleared(db) == 0
    failed = audit_actions(db, "clearing_failed")
    assert [(e.admin_id, e.details["attempt"], e.details["slot"]) for e in failed] == \
        [(None, 1, msk("12:05").isoformat()), (None, 2, msk("12:05").isoformat())]


def test_gives_up_after_three_attempts(app, client, clock, db, pair, scheduler, monkeypatch):
    set_schedule(app, "every:5")
    at(clock, msk("12:01"))
    payment(client, clock, pair)

    real_positions = clearing._positions

    def broken(*args):
        raise RuntimeError("сбой")

    monkeypatch.setattr(clearing, "_positions", broken)
    actions = []
    for second in range(MAX_ATTEMPTS + 1):
        at(clock, msk("12:05") + timedelta(seconds=30 * second + 1))
        actions.append(scheduler.tick().action)
    assert actions == ["failed", "failed", "gave_up", "checked"]
    assert len(audit_actions(db, "clearing_failed")) == MAX_ATTEMPTS
    monkeypatch.setattr(clearing, "_positions", real_positions)
    at(clock, msk("12:10:01"))
    assert scheduler.tick().action == "ran"  # следующий слот исполняет накопленное
    assert uncleared(db) == 0


# --- Очистка вызовов ----------------------------------------------------------------

def test_cleanup_old_challenges(app, client, clock, db, scheduler):
    at(clock, msk("10:00"))
    old = client.post("/api/v1/challenges").json()["challenge_id"]
    at(clock, msk("12:00"))
    fresh = client.post("/api/v1/challenges").json()["challenge_id"]
    at(clock, msk("10:03", day=1))  # старому вызову больше суток с конца срока, свежему меньше
    assert scheduler.tick().challenges_deleted == 1
    db.expire_all()
    assert {str(c.id) for c in db.scalars(select(m.Challenge))} == {fresh}
    assert old != fresh

    at(clock, msk("10:30", day=1))
    assert scheduler.tick().challenges_deleted is None  # не чаще раза в час
    at(clock, msk("12:03", day=1))
    assert scheduler.tick().challenges_deleted == 1
