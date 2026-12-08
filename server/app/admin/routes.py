"""Веб-интерфейс администратора: /admin (docs/07_Архитектура.md, раздел 5)."""

from __future__ import annotations

from fastapi import APIRouter, Depends, Form, Request
from fastapi.responses import RedirectResponse
from sqlalchemy.orm import Session

from ..db.session import get_db
from ..services import admins
from ..services.errors import ServiceError
from . import security
from .security import AdminSession, check_csrf, current_session
from .views import render

router = APIRouter(prefix="/admin")


def redirect(url: str) -> RedirectResponse:
    return RedirectResponse(url, status_code=303)


# --- Вход и выход ----------------------------------------------------------

@router.get("/login")
def login_page(request: Request):
    token = security.new_login_csrf()
    response = render(request, "login.html", login_csrf=token)
    _set_login_csrf(response, request, token)
    return response


@router.post("/login")
def login(
    request: Request,
    login: str = Form(""),
    password: str = Form(""),
    csrf_token: str = Form(""),
    db: Session = Depends(get_db),
):
    cookie_token = request.cookies.get(security.LOGIN_CSRF_COOKIE)
    if not cookie_token or cookie_token != csrf_token:
        raise security.CsrfError()
    settings = request.app.state.settings
    try:
        admin = admins.authenticate(
            db, login, password, max_attempts=settings.login_max_attempts, lock_minutes=settings.login_lock_minutes
        )
    except ServiceError as exc:
        token = security.new_login_csrf()
        response = render(request, "login.html", status_code=exc.status_code, error=exc.message, login=login, login_csrf=token)
        _set_login_csrf(response, request, token)
        return response
    response = redirect("/admin/")
    security.set_session_cookie(response, request, security.issue_token(settings.jwt_secret, admin.id, settings.admin_session_minutes))
    response.delete_cookie(security.LOGIN_CSRF_COOKIE, path=security.COOKIE_PATH)
    return response


def _set_login_csrf(response, request: Request, token: str) -> None:
    response.set_cookie(
        security.LOGIN_CSRF_COOKIE, token, max_age=600, path=security.COOKIE_PATH,
        httponly=True, secure=request.app.state.settings.cookie_secure, samesite="strict",
    )


@router.post("/logout")
def logout(csrf_token: str = Form(""), session: AdminSession = Depends(current_session)):
    check_csrf(session, csrf_token)
    response = redirect("/admin/login")
    security.clear_session_cookie(response)
    return response


@router.get("/")
def index(session: AdminSession = Depends(current_session)):
    return redirect("/admin/participants")
