"""Сессия администратора: JWT в cookie (HttpOnly, Secure, SameSite=Strict) и токен CSRF."""

from __future__ import annotations

import hashlib
import hmac
import secrets
import uuid
from dataclasses import dataclass

import jwt
from fastapi import Depends, Request
from sqlalchemy.orm import Session

from .. import clock
from ..db.models import Admin
from ..db.session import get_db

SESSION_COOKIE = "admin_session"
LOGIN_CSRF_COOKIE = "login_csrf"
COOKIE_PATH = "/admin"
ALGORITHM = "HS256"


class NotAuthenticated(Exception):
    """Нет действующей сессии: перенаправить на страницу входа."""


class CsrfError(Exception):
    """Токен CSRF отсутствует или неверен."""


@dataclass
class AdminSession:
    admin: Admin
    csrf_token: str


def issue_token(secret: bytes, admin_id: uuid.UUID, minutes: int) -> str:
    now = clock.now_ts()
    claims = {"sub": str(admin_id), "iat": now, "exp": now + minutes * 60, "jti": secrets.token_hex(16)}
    return jwt.encode(claims, secret, algorithm=ALGORITHM)


def csrf_for(secret: bytes, jti: str) -> str:
    """Токен CSRF привязан к сессии: HMAC от идентификатора JWT."""
    return hmac.new(secret, b"csrf:" + jti.encode(), hashlib.sha256).hexdigest()


def set_session_cookie(response, request: Request, token: str) -> None:
    settings = request.app.state.settings
    response.set_cookie(
        SESSION_COOKIE, token, max_age=settings.admin_session_minutes * 60, path=COOKIE_PATH,
        httponly=True, secure=settings.cookie_secure, samesite="strict",
    )


def clear_session_cookie(response) -> None:
    response.delete_cookie(SESSION_COOKIE, path=COOKIE_PATH)


def current_session(request: Request, db: Session = Depends(get_db)) -> AdminSession:
    secret = request.app.state.settings.jwt_secret
    token = request.cookies.get(SESSION_COOKIE)
    if not token:
        raise NotAuthenticated()
    try:
        # Время проверяется по часам узла (clock), чтобы тесты могли его сдвигать.
        claims = jwt.decode(token, secret, algorithms=[ALGORITHM], options={"verify_exp": False, "require": ["exp", "sub", "jti"]})
        admin_id = uuid.UUID(claims["sub"])
    except (jwt.PyJWTError, ValueError) as exc:
        raise NotAuthenticated() from exc
    if claims["exp"] <= clock.now_ts():
        raise NotAuthenticated()
    admin = db.get(Admin, admin_id)
    if admin is not None:
        db.expunge(admin)  # объект остается читаемым после rollback
    db.rollback()  # закрыть неявную транзакцию чтения: сервисы открывают свою
    if admin is None:
        raise NotAuthenticated()
    return AdminSession(admin=admin, csrf_token=csrf_for(secret, claims["jti"]))


def check_csrf(session: AdminSession, token: str | None) -> None:
    if not token or not hmac.compare_digest(token, session.csrf_token):
        raise CsrfError()


def new_login_csrf() -> str:
    return secrets.token_hex(16)
