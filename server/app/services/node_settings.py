"""Настройки узла: срок действия сертификатов и расписание клиринга."""

from __future__ import annotations

from dataclasses import dataclass, replace
from datetime import date, datetime, time, timedelta, timezone, tzinfo

from sqlalchemy.orm import Session

from protocol.certificates import DEFAULT_VALIDITY_DAYS

from .. import clock
from ..db.models import Setting

CERT_VALIDITY_DAYS = "cert_validity_days"
MAX_VALIDITY_DAYS = 90


def cert_validity_days(db: Session) -> int:
    """Возвращает срок действия новых сертификатов в днях."""
    setting = db.get(Setting, CERT_VALIDITY_DAYS)
    return int(setting.value) if setting else DEFAULT_VALIDITY_DAYS


def set_cert_validity_days(db: Session, admin_id, days: int) -> None:
    """Изменяет срок действия новых сертификатов. На уже выданные это не влияет."""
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


# --- Расписание клиринга --------------------------------------------------

CLEARING_SCHEDULE = "clearing_schedule"
CLEARING_SCHEDULE_SINCE = "clearing_schedule_since"  # когда расписание изменили, секунды Unix
MIN_INTERVAL, MAX_INTERVAL = 5, 1440
MAX_DAILY_TIMES = 24


@dataclass(frozen=True)
class Schedule:
    """Расписание клиринга по местному времени узла.

    Виды расписания:

    - off: клиринг запускает только администратор;
    - every: каждые minutes минут, отсчет начинается заново в полночь;
    - daily: каждый день в указанное время.

    В базе хранится строкой, например off, every:30 или daily:03:00,15:00.

    since содержит время, когда расписание задали. Более ранние слоты не считаются пропущенными,
    иначе включение расписания сразу запускало бы клиринг.
    """

    kind: str = "off"
    minutes: int | None = None
    times: tuple[time, ...] = ()
    since: datetime | None = None

    @property
    def text(self) -> str:
        """Расписание в том виде, в котором хранится в базе."""
        if self.kind == "every":
            return f"every:{self.minutes}"
        if self.kind == "daily":
            return "daily:" + ",".join(t.strftime("%H:%M") for t in self.times)
        return "off"

    @property
    def human(self) -> str:
        """Описание расписания для администратора."""
        if self.kind == "every":
            return f"каждые {self.minutes} мин"
        if self.kind == "daily":
            return "ежедневно в " + ", ".join(t.strftime("%H:%M") for t in self.times)
        return "выключено"

    def _day_slots(self, day: date, tz: tzinfo) -> list[datetime]:
        """Возвращает все слоты указанного дня в UTC."""
        if self.kind == "every":
            wall = [time(m // 60, m % 60) for m in range(0, 1440, self.minutes)]
        elif self.kind == "daily":
            wall = list(self.times)
        else:
            return []
        return [datetime.combine(day, t, tzinfo=tz).astimezone(timezone.utc) for t in wall]

    def _around(self, now: datetime, tz: tzinfo) -> list[datetime]:
        """Возвращает слоты за вчера, сегодня и завтра."""
        today = now.astimezone(tz).date()
        slots = []
        for shift in (-1, 0, 1):
            slots += self._day_slots(today + timedelta(days=shift), tz)
        return sorted(set(slots))

    def last_slot(self, now: datetime, tz: tzinfo) -> datetime | None:
        """Возвращает последний наступивший слот или None."""
        past = [s for s in self._around(now, tz) if s <= now and (self.since is None or s >= self.since)]
        return past[-1] if past else None

    def next_slot(self, now: datetime, tz: tzinfo) -> datetime | None:
        """Возвращает ближайший будущий слот или None."""
        future = [s for s in self._around(now, tz) if s > now]
        return future[0] if future else None


def parse_schedule(text: str) -> Schedule:
    """Разбирает строку расписания. Если она неверна, выбрасывает ServiceError."""
    from .errors import ServiceError

    def bad(message: str) -> ServiceError:
        return ServiceError("invalid_schedule", message)

    value = (text or "").strip().lower()
    if value == "off":
        return Schedule()
    kind, _, rest = value.partition(":")
    if kind == "every":
        if not rest.isdigit() or not MIN_INTERVAL <= int(rest) <= MAX_INTERVAL:
            raise bad(f"Интервал клиринга должен быть от {MIN_INTERVAL} до {MAX_INTERVAL} минут")
        return Schedule("every", minutes=int(rest))
    if kind == "daily":
        times = set()
        for part in rest.split(","):
            hh, sep, mm = part.strip().partition(":")
            if not (sep and len(hh) == 2 and len(mm) == 2 and hh.isdigit() and mm.isdigit()
                    and int(hh) < 24 and int(mm) < 60):
                raise bad("Время клиринга указывается как ЧЧ:ММ, например 03:00 или 15:30")
            times.add(time(int(hh), int(mm)))
        if len(times) > MAX_DAILY_TIMES:
            raise bad(f"Не больше {MAX_DAILY_TIMES} времен в сутки")
        return Schedule("daily", times=tuple(sorted(times)))
    raise bad("Расписание: off, every:N (минуты) или daily:ЧЧ:ММ[,ЧЧ:ММ…]")


def clearing_schedule(db: Session) -> Schedule:
    """Возвращает текущее расписание. По умолчанию оно выключено."""
    setting = db.get(Setting, CLEARING_SCHEDULE)
    if setting is None:
        return Schedule()
    since = db.get(Setting, CLEARING_SCHEDULE_SINCE)
    schedule = parse_schedule(setting.value)
    return replace(schedule, since=clock.to_dt(int(since.value))) if since else schedule


def set_clearing_schedule(db: Session, admin_id, text: str) -> Schedule:
    """Изменяет расписание клиринга и записывает это в журнал действий."""
    from . import audit

    schedule = parse_schedule(text)
    with db.begin():
        setting = db.get(Setting, CLEARING_SCHEDULE, with_for_update=True)
        old = setting.value if setting else None
        if setting is None:
            db.add(Setting(key=CLEARING_SCHEDULE, value=schedule.text))
        else:
            setting.value = schedule.text
        since = db.get(Setting, CLEARING_SCHEDULE_SINCE, with_for_update=True)
        if since is None:
            db.add(Setting(key=CLEARING_SCHEDULE_SINCE, value=str(clock.now_ts())))
        else:
            since.value = str(clock.now_ts())
        audit.record(db, admin_id, "settings_changed", key=CLEARING_SCHEDULE, old=old, new=schedule.text)
    return schedule


def next_clearing_at(db: Session, tz: tzinfo, now: datetime) -> datetime | None:
    """Возвращает время следующего клиринга или None, если расписание выключено."""
    return clearing_schedule(db).next_slot(now, tz)
