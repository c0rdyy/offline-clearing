"""Страницы панели оператора: формы подтверждения, транзакции, представление значений."""

import re
from datetime import datetime, timezone

import pytest

from acceptance.node import parse_accounts
from app.admin import views
from conftest import page_csrf
from helpers import new_participant, registered_device

PAGES = ["participants", "participants/new", "transactions", "clearing", "clearing/new", "violations", "audit", "settings"]


@pytest.mark.parametrize("page", PAGES)
def test_pages_open_on_empty_node(admin_client, page):
    response = admin_client.get(f"/admin/{page}")
    assert response.status_code == 200
    assert response.text.count('aria-current="page"') == 1
    assert "style=" not in response.text  # политика CSP запрещает встроенные стили


@pytest.mark.parametrize("page", [*PAGES, "clearing/1"])
def test_pages_require_login(client, page):
    response = client.get(f"/admin/{page}", follow_redirects=False)
    assert response.status_code == 303 and response.headers["location"] == "/admin/login"


@pytest.mark.parametrize("path", ["style.css", "panel.js", "fonts/Inter-Regular.woff2", "fonts/Inter-Bold.woff2"])
def test_static_files(client, path):
    assert client.get(f"/admin/static/{path}").status_code == 200


# --- Действия над участником ---------------------------------------------------

def test_actions_match_participant_status(app, admin_client):
    pending, _ = new_participant(app, "Новый", 0)
    active = registered_device(app, admin_client, "Активный").participant_id

    def actions(pid):
        page = admin_client.get(f"/admin/participants/{pid}").text
        return set(re.findall(rf'href="/admin/participants/{pid}/([a-z-]+)"', page))

    assert actions(pending) == {"deposit", "registration-code"}
    assert actions(active) == {"deposit", "suspend"}
    # Страница недоступного действия возвращает на карточку участника.
    response = admin_client.get(f"/admin/participants/{active}/registration-code", follow_redirects=False)
    assert response.status_code == 303 and response.headers["location"] == f"/admin/participants/{active}"


def test_suspend_and_resume_through_forms(app, admin_client):
    pid = registered_device(app, admin_client, "A").participant_id
    url = f"/admin/participants/{pid}"
    assert "Приостановка оплаты" in admin_client.get(f"{url}/suspend").text
    page = admin_client.post(f"{url}/suspend", data={"reason": "Утеря", "csrf_token": page_csrf(admin_client, f"{url}/suspend")}).text
    assert "Участник приостановлен" in page and "Причина приостановки: Утеря" in page
    assert "Возобновление оплаты" in admin_client.get(f"{url}/resume").text
    page = admin_client.post(f"{url}/resume", data={"csrf_token": page_csrf(admin_client, f"{url}/resume")}).text
    assert "Приостановка снята" in page and "Доступна" in page


def test_deposit_form_keeps_wrong_amount(app, admin_client):
    pid, _ = new_participant(app, "A", 0)
    url = f"/admin/participants/{pid}/deposit"
    response = admin_client.post(url, data={"amount": "12,345", "csrf_token": page_csrf(admin_client, url)})
    assert response.status_code == 400
    assert 'value="12,345"' in response.text and "не более двух знаков" in response.text


def test_unknown_participant(admin_client):
    url = "/admin/participants/00000000-0000-0000-0000-000000000000"
    assert admin_client.get(url).status_code == 404
    assert admin_client.get(f"{url}/deposit").status_code == 404
    assert admin_client.get(f"{url}/delete").status_code == 422


def test_names_are_escaped(app, admin_client):
    new_participant(app, '<b title="x">', 0)
    page = admin_client.get("/admin/participants").text
    assert "<b title" not in page
    assert [a.name for a in parse_accounts(page).values()] == ['<b title="x">']


def test_acceptance_reads_accounts(app, admin_client):
    pid = registered_device(app, admin_client, "A", deposit=100_050, reserve=50_000).participant_id
    account = parse_accounts(admin_client.get("/admin/participants").text)[pid]
    assert (account.name, account.status, account.balance, account.reserved) == ("A", "активен", 50_050, 50_000)


# --- Транзакции ----------------------------------------------------------------

def test_transactions_page(app, admin_client, clock):
    a, b = registered_device(app, admin_client, "Анна"), registered_device(app, admin_client, "Борис")
    clock.advance(60)
    b.receive(a.pay(b, 1_000, clock.now), a, clock.now)
    b.sync(admin_client)
    page = admin_client.get("/admin/transactions").text
    assert "10\u00a0₽" in page and "На сервере" in page and "Исполнена" not in page
    assert page.index("Анна") < page.index("Борис")
    assert a.participant_id.hex[:4].upper() in page

    admin_client.post("/admin/clearing", data={"csrf_token": page_csrf(admin_client)})
    page = admin_client.get("/admin/transactions").text
    assert "Исполнена" in page and "На сервере" not in page


# --- Представление значений ----------------------------------------------------

@pytest.mark.parametrize("kopecks, expected", [
    (0, "0\u00a0₽"), (1_265_000, "12\u202f650\u00a0₽"), (1_050, "10,50\u00a0₽"), (-290_000, "−2\u202f900\u00a0₽"), (None, "—"),
])
def test_rub(kopecks, expected):
    assert views.rub(kopecks) == expected


@pytest.mark.parametrize("count, expected", [
    (0, "0 операций"), (1, "1 операция"), (3, "3 операции"), (5, "5 операций"), (11, "11 операций"),
    (12, "12 операций"), (21, "21 операция"), (22, "22 операции"), (111, "111 операций"),
])
def test_plural(count, expected):
    assert views.plural(count, "операция", "операции", "операций") == expected


def test_time_in_node_timezone(app, clock):
    context = {"tz": app.state.settings.node_tz}
    assert ">15 дек., 02:30<" in views.time(context, datetime(2026, 12, 14, 23, 30, tzinfo=timezone.utc))
    assert ">1 янв. 2025, 03:00<" in views.time(context, datetime(2025, 1, 1, tzinfo=timezone.utc))
    assert views.time(context, None) == "—"
