"""Отказы веб-интерфейса администратора: неизвестные объекты, повторные действия, неверный ввод."""

import uuid

import pytest
from sqlalchemy import func, select

from app.db.models import Account, ClearingRun, LedgerEntry, Participant
from conftest import do_login, page_csrf
from helpers import new_participant, registered_device


def post(client, url, **data):
    return client.post(url, data={**data, "csrf_token": page_csrf(client)}, follow_redirects=False)


def test_index_redirects_to_participants(admin_client):
    response = admin_client.get("/admin/", follow_redirects=False)
    assert response.status_code == 303
    assert response.headers["location"] == "/admin/participants"


def test_logout_ends_session(admin_client):
    response = post(admin_client, "/admin/logout")
    assert response.headers["location"] == "/admin/login"
    page = admin_client.get("/admin/participants", follow_redirects=False)
    assert page.headers["location"] == "/admin/login"


@pytest.mark.parametrize("action", ["", "/deposit", "/suspend", "/resume", "/registration-code"])
def test_unknown_participant(admin_client, action):
    url = f"/admin/participants/{uuid.uuid4()}{action}"
    response = post(admin_client, url, amount="1") if action else admin_client.get(url)
    assert response.status_code == 404
    assert "Участник не найден" in response.text


def test_unknown_clearing_run(admin_client):
    response = admin_client.get("/admin/clearing/12345")
    assert response.status_code == 404
    assert "Сеанс клиринга не найден" in response.text


def test_registration_code_refused_after_registration(app, admin_client):
    device = registered_device(app, admin_client, "Алиса")
    response = post(admin_client, f"/admin/participants/{device.participant_id}/registration-code")
    assert response.status_code == 400
    assert "Участник уже зарегистрирован" in response.text


@pytest.mark.parametrize("amount", ["", "0", "-5", "1e3", "1,234", "10 000 000 000 000,01", "сто"])
def test_deposit_rejects_amount(app, admin_client, db, amount):
    participant_id, _ = new_participant(app, "Борис", 0)
    response = post(admin_client, f"/admin/participants/{participant_id}/deposit", amount=amount)
    assert response.status_code == 400
    account = db.scalar(select(Account).where(Account.participant_id == participant_id))
    assert account.balance == 0
    assert db.scalar(select(func.count()).select_from(LedgerEntry)) == 0


@pytest.mark.parametrize("amount, kopecks", [("0,01", 1), ("1 234,5 ₽", 123_450), ("10000000000000", 10**15)])
def test_deposit_accepts_amount(app, admin_client, db, amount, kopecks):
    participant_id, _ = new_participant(app, "Борис", 0)
    assert post(admin_client, f"/admin/participants/{participant_id}/deposit", amount=amount).status_code == 303
    assert db.scalar(select(Account.balance).where(Account.participant_id == participant_id)) == kopecks


@pytest.mark.parametrize("name, accepted", [("", False), ("   ", False), ("ш" * 16, True), ("ш" * 17, False), ("a" * 32, True)])
def test_participant_name_limits(admin_client, db, name, accepted):
    response = post(admin_client, "/admin/participants", name=name, initial_deposit="0")
    assert response.status_code == (200 if accepted else 400)
    assert db.scalar(select(func.count()).select_from(Participant)) == int(accepted)


def test_participant_name_is_escaped(admin_client):
    post(admin_client, "/admin/participants", name="<script>x</script>", initial_deposit="0")
    page = admin_client.get("/admin/participants").text
    assert "<script>x</script>" not in page
    assert "&lt;script&gt;x&lt;/script&gt;" in page


def test_empty_clearing_run_by_hand(admin_client, db):
    response = post(admin_client, "/admin/clearing")
    assert response.status_code == 303
    run = db.scalar(select(ClearingRun))
    assert (run.tx_count, run.total_amount, run.status) == (0, 0, "finished")
    assert admin_client.get(f"/admin/clearing/{run.id}").status_code == 200


def test_login_works_again_after_lock_expires(client, admin, clock):
    for _ in range(5):
        do_login(client, password="wrong password")
    assert do_login(client).status_code == 401
    clock.advance(15 * 60 + 1)
    assert do_login(client).status_code == 303
