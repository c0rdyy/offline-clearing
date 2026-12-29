"""E4: расписание клиринга в веб-интерфейсе и next_clearing_at в API (docs/10, пп. 4.4, 4.5)."""

from datetime import datetime, time, timedelta, timezone
from zoneinfo import ZoneInfo

from sqlalchemy import select

from app import clock as clock_module
from app.db import models as m
from app.scheduler import Scheduler
from app.services import clearing, node_settings
from conftest import T0, do_login, page_csrf
from helpers import registered_device

MSK = ZoneInfo("Europe/Moscow")
DAY = clock_module.to_dt(T0).astimezone(MSK).date() + timedelta(days=1)


def msk(hhmm: str) -> datetime:
    return datetime.combine(DAY, time.fromisoformat(hhmm), tzinfo=MSK).astimezone(timezone.utc)


def at(clock, moment: datetime, client=None) -> None:
    """Перевести часы; сессия администратора живет час, поэтому после перевода входим снова."""
    clock.now = int(moment.timestamp())
    if client is not None:
        assert do_login(client).status_code == 303


def save_schedule(client, **fields):
    data = {"csrf_token": page_csrf(client, "/admin/settings"), "mode": "off", "interval": "", "times": ""}
    data.update(fields)
    return client.post("/admin/settings/schedule", data=data, follow_redirects=False)


def set_schedule(app, text):
    with app.state.session_factory() as session:
        node_settings.set_clearing_schedule(session, None, text)


# --- API -------------------------------------------------------------------------------

def test_node_next_clearing_at(app, client, clock):
    at(clock, msk("12:47"))
    assert client.get("/api/v1/node").json()["next_clearing_at"] is None
    set_schedule(app, "every:30")
    assert client.get("/api/v1/node").json()["next_clearing_at"] == int(msk("13:00").timestamp())
    set_schedule(app, "daily:03:00,15:00")
    assert client.get("/api/v1/node").json()["next_clearing_at"] == int(msk("15:00").timestamp())


def test_sync_next_clearing_at(app, client, clock):
    device = registered_device(app, client, "A")
    at(clock, msk("12:47"))
    assert device.sync(client).json()["next_clearing_at"] is None
    set_schedule(app, "every:5")
    assert device.sync(client).json()["next_clearing_at"] == int(msk("12:50").timestamp())


# --- Настройки ---------------------------------------------------------------------------

def test_settings_page_shows_schedule_form(admin_client):
    page = admin_client.get("/admin/settings")
    assert "Клиринг по расписанию" in page.text
    assert "Сейчас: <strong>выключено</strong>" in page.text
    assert "Время узла: Europe/Moscow" in page.text


def test_save_interval_schedule(admin, admin_client, db):
    response = save_schedule(admin_client, mode="every", interval=" 5 ")
    assert response.status_code == 303
    assert "Сейчас: <strong>каждые 5 мин</strong>" in admin_client.get("/admin/settings").text
    record = db.scalars(select(m.AdminAuditLog).where(m.AdminAuditLog.action == "settings_changed")).one()
    assert record.admin_id == admin.id
    assert record.details == {"key": "clearing_schedule", "old": None, "new": "every:5"}


def test_save_daily_schedule(admin_client, db):
    assert save_schedule(admin_client, mode="daily", times="15:00; 03:00").status_code == 303
    assert node_settings.clearing_schedule(db).text == "daily:03:00,15:00"
    assert save_schedule(admin_client, mode="off").status_code == 303
    db.expire_all()
    assert node_settings.clearing_schedule(db).kind == "off"


def test_invalid_schedule_form(admin_client, db):
    response = save_schedule(admin_client, mode="every", interval="2")
    assert response.status_code == 400
    assert "Интервал клиринга должен быть от 5 до 1440 минут" in response.text
    assert 'value="2"' in response.text  # введенное значение остается в форме
    assert save_schedule(admin_client, mode="daily", times="25:00").status_code == 400
    assert save_schedule(admin_client, mode="hourly").status_code == 400
    assert node_settings.clearing_schedule(db).kind == "off"


def test_schedule_form_needs_csrf(admin_client, db):
    response = admin_client.post("/admin/settings/schedule", data={"mode": "every", "interval": "5"},
                                 follow_redirects=False)
    assert response.status_code == 403
    assert node_settings.clearing_schedule(db).kind == "off"


def test_schedule_form_needs_login(client, db):
    response = client.post("/admin/settings/schedule", data={"mode": "every", "interval": "5"},
                           follow_redirects=False)
    assert response.status_code == 303 and response.headers["location"] == "/admin/login"
    assert node_settings.clearing_schedule(db).kind == "off"


# --- Страница клиринга ------------------------------------------------------------------

def test_clearing_page_schedule_and_sources(app, admin, admin_client, clock, db):
    a, b = registered_device(app, admin_client, "A"), registered_device(app, admin_client, "B")
    at(clock, msk("12:01"), admin_client)
    page = admin_client.get("/admin/clearing").text
    assert "Выключено" in page and "Только вручную" in page

    set_schedule(app, "every:5")
    tx = a.pay(b, 1_000, clock.now)
    b.receive(tx, a, clock.now)
    b.sync(admin_client)
    page = admin_client.get("/admin/clearing").text
    next_run = page.split("Следующий запуск")[1].split("</dd>")[0]
    assert msk("12:05").astimezone(MSK).strftime("%d.%m.%Y %H:%M:%S") in next_run

    at(clock, msk("12:05:10"), admin_client)
    assert Scheduler(app.state.session_factory, MSK).tick().action == "ran"
    with app.state.session_factory() as session:
        clearing.run_clearing(session, admin.id)
    page = admin_client.get("/admin/clearing").text
    slot = page.split("По расписанию")[1].split("</td>")[0]
    assert msk("12:05").astimezone(MSK).strftime("%d.%m.%Y %H:%M:%S") in slot
    assert "Вручную" in page

    run = db.scalars(select(m.ClearingRun).where(m.ClearingRun.trigger == m.ClearingTrigger.scheduled)).one()
    assert "По расписанию" in admin_client.get(f"/admin/clearing/{run.id}").text


def test_clearing_page_shows_last_failure(app, admin_client, clock, monkeypatch):
    a, b = registered_device(app, admin_client, "A"), registered_device(app, admin_client, "B")
    set_schedule(app, "every:5")
    at(clock, msk("12:01"))
    tx = a.pay(b, 1_000, clock.now)
    b.receive(tx, a, clock.now)
    b.sync(admin_client)

    def broken(*args):
        raise RuntimeError("нет связи с СУБД")

    monkeypatch.setattr(clearing, "_positions", broken)
    at(clock, msk("12:05:10"), admin_client)
    assert Scheduler(app.state.session_factory, MSK).tick().action == "failed"
    page = admin_client.get("/admin/clearing").text
    assert "Последняя неудача" in page
    assert "попытка 1 из 3: RuntimeError: нет связи с СУБД" in page
