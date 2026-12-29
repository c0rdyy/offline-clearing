"""Воспроизведение найденных ошибок узла (docs/14_Полное_тестирование.md, раздел 5).

Каждый тест описывает правильное поведение и помечен xfail(strict=True): пока ошибка
есть, тест считается ожидаемо упавшим, а после исправления набор тестов сообщит,
что пометку пора снять.
"""

import pytest
from fastapi.testclient import TestClient

from app.services import clearing
from conftest import page_csrf
from helpers import Device, b64, new_participant, registered_device
from protocol import crypto


def defect(number: str):
    return pytest.mark.xfail(strict=True, reason=f"Ошибка {number}, docs/14_Полное_тестирование.md")


@defect("Б-03")
def test_payment_accepted_after_clearing_becomes_cleared(app, client, clock, db):
    payer, payee = registered_device(app, client, "Алиса"), registered_device(app, client, "Борис")
    payee.receive(payer.pay(payee, 100, clock.now), payer, clock.now)
    late = payer.pay(payee, 700, clock.now)
    payer.sync(client)
    clearing.run_clearing(db, None)
    known = payee.sync(client).json()["clearing_report"]["run_id"]
    # Получатель сканирует код уже после клиринга, в котором платеж исполнен.
    payee.receive(late, payer, clock.now)
    report = payee.sync(client, known_clearing_run_id=known).json()["clearing_report"]
    assert b64(crypto.sha256(late.to_bytes())) in report["cleared_tx_hashes"]


@defect("Б-04")
def test_device_registers_with_new_code_after_lost_response(app, client, clock):
    _, code = new_participant(app, "Алиса", 1_000)
    device = Device("Алиса")
    device.register(client, code, 500)  # узел зарегистрировал, ответ до устройства не дошел
    _, second_code = new_participant(app, "Алиса", 1_000)
    assert device.register(client, second_code, 500).status_code == 200


@pytest.fixture
def lenient_admin(app, admin_client):
    """Тот же вход администратора, но сбой узла приходит ответом 500, а не исключением."""
    with TestClient(app, base_url="https://testserver", raise_server_exceptions=False) as own:
        own.cookies = admin_client.cookies
        yield own


@defect("Б-05")
@pytest.mark.parametrize("path, data", [
    ("/admin/participants", {"name": "Алиса", "initial_deposit": "²"}),
    ("/admin/participants", {"name": "Али\0са", "initial_deposit": "0"}),
    ("/admin/settings/schedule", {"mode": "every", "interval": "²"}),
    ("/admin/settings/schedule", {"mode": "daily", "times": "0²:00"}),
])
def test_unusual_characters_in_forms(lenient_admin, path, data):
    response = lenient_admin.post(path, data={**data, "csrf_token": page_csrf(lenient_admin)})
    assert response.status_code == 400


@defect("Б-05")
def test_huge_clearing_run_number(lenient_admin):
    assert lenient_admin.get("/admin/clearing/99999999999999999999").status_code == 404


@defect("Б-06")
@pytest.mark.parametrize("path", ["/admin/participants/abc", "/admin/clearing/abc", "/admin/nope"])
def test_wrong_address_shows_page(lenient_admin, path):
    response = lenient_admin.get(path)
    assert response.status_code == 404
    assert response.headers["content-type"].startswith("text/html")
