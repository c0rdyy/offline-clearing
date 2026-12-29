"""Маршруты панели оператора (/admin)."""

from __future__ import annotations

import uuid
from typing import Literal

from fastapi import APIRouter, Depends, Form, Request
from fastapi.responses import RedirectResponse
from sqlalchemy.orm import Session

from .. import clock
from ..db.models import ParticipantStatus
from ..db.session import get_db
from ..services import admins, clearing, node_settings, participants, queries
from ..services.errors import ServiceError
from . import security
from .security import AdminSession, check_csrf, current_session
from .views import AmountError, audit_row, parse_rubles, payment_state, render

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


# --- Участники -------------------------------------------------------------

@router.get("/participants")
def participants_page(request: Request, session: AdminSession = Depends(current_session), db: Session = Depends(get_db)):
    return render(request, "participants.html", session, rows=queries.participants(db))


@router.post("/participants")
def create_participant(
    request: Request,
    name: str = Form(""),
    initial_deposit: str = Form("0"),
    csrf_token: str = Form(""),
    session: AdminSession = Depends(current_session),
    db: Session = Depends(get_db),
):
    check_csrf(session, csrf_token)
    try:
        amount = parse_rubles(initial_deposit or "0")
        created = participants.create_participant(db, session.admin.id, name, amount)
    except (ServiceError, AmountError) as exc:
        db.rollback()
        return render(request, "participant_new.html", session, status_code=400,
                      error=getattr(exc, "message", str(exc)), form_name=name, form_deposit=initial_deposit)
    return render(request, "registration_code.html", session, participant=created.participant,
                  code=created.registration_code, expires=created.participant.registration_code_expires)


# Объявлен раньше /participants/{participant_id}, иначе «new» разбиралось бы как идентификатор.
@router.get("/participants/new")
def new_participant_page(request: Request, session: AdminSession = Depends(current_session)):
    return render(request, "participant_new.html", session)


@router.get("/participants/{participant_id}")
def participant_page(
    request: Request, participant_id: uuid.UUID, notice: str | None = None,
    session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    return _participant_page(request, session, db, participant_id, notice=_NOTICES.get(notice or ""))


_NOTICES = {
    "deposit": "Сумма зачислена на счёт",
    "suspended": "Участник приостановлен",
    "resumed": "Приостановка снята",
}

# Действия, для которых есть страница подтверждения, и статусы участника, в которых они возможны.
_ACTIONS = {
    "deposit": set(ParticipantStatus),
    "registration-code": {ParticipantStatus.pending},
    "suspend": {ParticipantStatus.active},
    "resume": {ParticipantStatus.suspended},
}


def _participant_page(request, session, db, participant_id, status_code=200, **extra):
    try:
        card = queries.participant_card(db, participant_id)
    except ServiceError as exc:
        return render(request, "message.html", session, status_code=exc.status_code, error=exc.message)
    return render(request, "participant.html", session, status_code=status_code, card=card,
                  names=queries.participant_names(db), payment_state=payment_state(card), **extra)


@router.get("/participants/{participant_id}/{action}")
def participant_action_page(
    request: Request, participant_id: uuid.UUID, action: Literal["deposit", "registration-code", "suspend", "resume"],
    session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    return _participant_action_page(request, session, db, participant_id, action)


def _participant_action_page(request, session, db, participant_id, action, status_code=200, **extra):
    try:
        card = queries.participant_card(db, participant_id)
    except ServiceError as exc:
        return render(request, "message.html", session, status_code=exc.status_code, error=exc.message)
    if card.participant.status not in _ACTIONS[action]:
        return redirect(f"/admin/participants/{participant_id}")
    return render(request, "participant_action.html", session, status_code=status_code, card=card, action=action, **extra)


@router.post("/participants/{participant_id}/deposit")
def deposit(
    request: Request, participant_id: uuid.UUID, amount: str = Form(""), csrf_token: str = Form(""),
    session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    check_csrf(session, csrf_token)
    try:
        participants.deposit(db, session.admin.id, participant_id, parse_rubles(amount))
    except (ServiceError, AmountError) as exc:
        db.rollback()
        return _participant_action_page(request, session, db, participant_id, "deposit", status_code=400,
                                        error=getattr(exc, "message", str(exc)), form_amount=amount)
    return redirect(f"/admin/participants/{participant_id}?notice=deposit")


@router.post("/participants/{participant_id}/registration-code")
def registration_code(
    request: Request, participant_id: uuid.UUID, csrf_token: str = Form(""),
    session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    check_csrf(session, csrf_token)
    try:
        code = participants.new_registration_code(db, session.admin.id, participant_id)
    except ServiceError as exc:
        db.rollback()
        return _participant_page(request, session, db, participant_id, status_code=400, error=exc.message)
    card = queries.participant_card(db, participant_id)
    return render(request, "registration_code.html", session, participant=card.participant, code=code,
                  expires=card.participant.registration_code_expires)


@router.post("/participants/{participant_id}/suspend")
def suspend(
    request: Request, participant_id: uuid.UUID, reason: str = Form(""), csrf_token: str = Form(""),
    session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    check_csrf(session, csrf_token)
    try:
        participants.suspend(db, session.admin.id, participant_id, reason)
    except ServiceError as exc:
        db.rollback()
        return _participant_page(request, session, db, participant_id, status_code=400, error=exc.message)
    return redirect(f"/admin/participants/{participant_id}?notice=suspended")


@router.post("/participants/{participant_id}/resume")
def resume(
    request: Request, participant_id: uuid.UUID, csrf_token: str = Form(""),
    session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    check_csrf(session, csrf_token)
    try:
        participants.resume(db, session.admin.id, participant_id)
    except ServiceError as exc:
        db.rollback()
        return _participant_page(request, session, db, participant_id, status_code=400, error=exc.message)
    return redirect(f"/admin/participants/{participant_id}?notice=resumed")


# --- Транзакции --------------------------------------------------------------

@router.get("/transactions")
def transactions_page(request: Request, session: AdminSession = Depends(current_session), db: Session = Depends(get_db)):
    return render(request, "transactions.html", session, transactions=queries.transactions(db),
                  names=queries.participant_names(db), limit=queries.TRANSACTIONS_LIMIT)


# --- Настройки -----------------------------------------------------------------

def _settings_page(request, session, db, *, status_code=200, error=None, notice=None, days=None, form=None):
    schedule = node_settings.clearing_schedule(db)
    if form is None:
        form = {"mode": schedule.kind, "interval": str(schedule.minutes or 5),
                "times": ", ".join(t.strftime("%H:%M") for t in schedule.times) or "03:00"}
    return render(request, "settings.html", session, status_code=status_code, error=error, notice=notice,
                  days=node_settings.cert_validity_days(db) if days is None else days,
                  schedule=schedule, form=form)


@router.get("/settings")
def settings_page(request: Request, saved: int = 0, session: AdminSession = Depends(current_session), db: Session = Depends(get_db)):
    return _settings_page(request, session, db, notice="Настройки сохранены" if saved else None)


def schedule_text(mode: str, interval: str, times: str) -> str:
    """Поля формы → строка расписания для node_settings.parse_schedule."""
    if mode == "every":
        return f"every:{interval.strip()}"
    if mode == "daily":
        return "daily:" + ",".join(t.strip() for t in times.replace(";", ",").split(","))
    return "off" if mode == "off" else mode


@router.post("/settings/schedule")
def save_schedule(
    request: Request, mode: str = Form("off"), interval: str = Form(""), times: str = Form(""),
    csrf_token: str = Form(""), session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    check_csrf(session, csrf_token)
    try:
        node_settings.set_clearing_schedule(db, session.admin.id, schedule_text(mode, interval, times))
    except ServiceError as exc:
        db.rollback()
        return _settings_page(request, session, db, status_code=400, error=exc.message,
                              form={"mode": mode, "interval": interval, "times": times})
    return redirect("/admin/settings?saved=1")


@router.post("/settings")
def save_settings(
    request: Request, cert_validity_days: str = Form(""), csrf_token: str = Form(""),
    session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    check_csrf(session, csrf_token)
    try:
        days = int(cert_validity_days)
    except ValueError:
        days = 0
    try:
        node_settings.set_cert_validity_days(db, session.admin.id, days)
    except ServiceError as exc:
        db.rollback()
        return _settings_page(request, session, db, status_code=400, error=exc.message, days=cert_validity_days)
    return redirect("/admin/settings?saved=1")


# --- Аудит -------------------------------------------------------

@router.get("/audit")
def audit_page(request: Request, session: AdminSession = Depends(current_session), db: Session = Depends(get_db)):
    entries = [audit_row(entry, login) for entry, login in queries.audit_log(db)]
    return render(request, "audit.html", session, entries=entries, names=queries.participant_names(db))


# --- Нарушения ---------------------------------------------------------------

@router.get("/violations")
def violations_page(request: Request, session: AdminSession = Depends(current_session), db: Session = Depends(get_db)):
    return render(request, "violations.html", session, rows=queries.violations(db), names=queries.participant_names(db))


# --- Клиринг -------------------------------------------------------------------

def _clearing_page(request, session, db, *, status_code=200, error=None):
    tz = request.app.state.settings.node_tz
    return render(request, "clearing.html", session, status_code=status_code, error=error,
                  runs=queries.clearing_runs(db), pending=queries.pending_clearing(db),
                  schedule=node_settings.clearing_schedule(db),
                  next_at=node_settings.next_clearing_at(db, tz, clock.now_dt()),
                  failure=queries.last_clearing_failure(db))


@router.get("/clearing")
def clearing_page(request: Request, session: AdminSession = Depends(current_session), db: Session = Depends(get_db)):
    return _clearing_page(request, session, db)


@router.post("/clearing")
def start_clearing(
    request: Request, csrf_token: str = Form(""),
    session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    check_csrf(session, csrf_token)
    try:
        run = clearing.run_clearing(db, session.admin.id)
    except ServiceError as exc:
        db.rollback()
        return _clearing_page(request, session, db, status_code=exc.status_code, error=exc.message)
    return redirect(f"/admin/clearing/{run.id}")


@router.get("/clearing/new")
def new_clearing_page(request: Request, session: AdminSession = Depends(current_session), db: Session = Depends(get_db)):
    return render(request, "clearing_new.html", session, pending=queries.pending_clearing(db))


@router.get("/clearing/{run_id}")
def clearing_run_page(
    request: Request, run_id: int, session: AdminSession = Depends(current_session), db: Session = Depends(get_db),
):
    try:
        details = queries.clearing_run(db, run_id)
    except ServiceError as exc:
        return render(request, "message.html", session, status_code=exc.status_code, error=exc.message)
    return render(request, "clearing_run.html", session, d=details, names=queries.participant_names(db))
