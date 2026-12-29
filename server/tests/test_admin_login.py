"""Вход администратора: неверный пароль, блокировка, защита от CSRF."""

from sqlalchemy import select

from app.db.models import Admin, AdminAuditLog
from conftest import ADMIN_PASSWORD, do_login, login_csrf


def test_login_sets_secure_cookie(client, admin, clock):
    response = do_login(client)
    assert response.status_code == 303
    assert response.headers["location"] == "/admin/"
    cookie = response.headers["set-cookie"]
    assert "admin_session=" in cookie
    for flag in ("HttpOnly", "Secure", "SameSite=strict", "Path=/admin"):
        assert flag.lower() in cookie.lower()


def test_pages_require_login(client, admin, clock):
    response = client.get("/admin/", follow_redirects=False)
    assert response.status_code == 303
    assert response.headers["location"] == "/admin/login"
    do_login(client)
    assert client.get("/admin/", follow_redirects=False).headers["location"] == "/admin/participants"


def test_wrong_password(client, admin, clock, db):
    response = do_login(client, password="wrong password")
    assert response.status_code == 401
    assert "Неверный логин или пароль" in response.text
    assert "admin_session" not in response.headers.get("set-cookie", "")
    assert db.scalar(select(Admin)).failed_attempts == 1


def test_unknown_login_same_message(client, admin, clock):
    response = do_login(client, login="nobody")
    assert response.status_code == 401
    assert "Неверный логин или пароль" in response.text


def test_lockout_after_five_failures(client, admin, clock, db):
    for _ in range(5):
        assert do_login(client, password="wrong password").status_code == 401
    # Во время блокировки не подходит и верный пароль.
    response = do_login(client)
    assert response.status_code == 401
    assert "заблокирован" in response.text
    # Через 15 минут блокировка снимается.
    clock.advance(15 * 60 + 1)
    assert do_login(client).status_code == 303
    actions = [a.action for a in db.scalars(select(AdminAuditLog).order_by(AdminAuditLog.id))]
    assert actions[:7] == ["admin_created", "login_failed", "login_failed", "login_failed", "login_failed", "login_blocked", "login_locked"]
    assert actions[-1] == "login"


def test_login_requires_csrf(client, admin, clock):
    login_csrf(client)
    response = client.post("/admin/login", data={"login": "admin", "password": ADMIN_PASSWORD, "csrf_token": "forged"})
    assert response.status_code == 403


def test_session_expires(client, admin, clock):
    do_login(client)
    clock.advance(61 * 60)
    assert client.get("/admin/", follow_redirects=False).headers["location"] == "/admin/login"


def test_forged_token_rejected(client, admin, clock):
    import jwt

    token = jwt.encode({"sub": str(admin.id), "exp": clock.now + 600, "jti": "x"}, "other-secret-0123456789abcdef-0123456", algorithm="HS256")
    client.cookies.set("admin_session", token, path="/admin")
    assert client.get("/admin/", follow_redirects=False).headers["location"] == "/admin/login"


def test_logout_requires_csrf(admin_client):
    assert admin_client.post("/admin/logout", data={"csrf_token": "bad"}).status_code == 403


def test_weak_password_rejected(app, database_url):
    import pytest

    from app.services import admins
    from app.services.errors import ServiceError

    with app.state.session_factory() as session, pytest.raises(ServiceError):
        admins.create_admin(session, "second", "short")


def test_cli_create_admin(database_url, monkeypatch, db):
    from app import cli

    monkeypatch.setenv("DATABASE_URL", database_url)
    monkeypatch.setenv("ADMIN_PASSWORD", "another long password")
    assert cli.main(["create-admin", "operator"]) == 0
    assert db.scalar(select(Admin).where(Admin.login == "operator")) is not None
    assert cli.main(["create-admin", "operator"]) == 1
