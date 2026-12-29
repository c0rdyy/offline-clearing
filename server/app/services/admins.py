"""Администраторы: создание, проверка пароля и блокировка после неудачных попыток."""

from __future__ import annotations

from datetime import timedelta

from argon2 import PasswordHasher
from argon2.exceptions import InvalidHashError, VerificationError
from sqlalchemy import select
from sqlalchemy.orm import Session

from .. import clock
from ..db.models import Admin
from . import audit
from .errors import Conflict, ServiceError

_hasher = PasswordHasher()  # Argon2id, для каждого хеша своя соль
# Проверяется, если логина нет в базе. Иначе по времени ответа можно было бы узнать,
# какие логины существуют.
_DUMMY_HASH = _hasher.hash("dummy-password-for-timing")

MIN_PASSWORD_LENGTH = 10


class LoginError(ServiceError):
    """Вход отклонен."""

    status_code = 401


def hash_password(password: str) -> str:
    """Возвращает хеш пароля для хранения в базе."""
    return _hasher.hash(password)


def create_admin(db: Session, login: str, password: str) -> Admin:
    """Создает администратора и записывает это в журнал действий."""
    login = login.strip()
    if not login:
        raise ServiceError("invalid_login", "Логин не может быть пустым")
    if len(password) < MIN_PASSWORD_LENGTH:
        raise ServiceError("weak_password", f"Пароль должен содержать не менее {MIN_PASSWORD_LENGTH} символов")
    with db.begin():
        if db.scalar(select(Admin).where(Admin.login == login)):
            raise Conflict("admin_exists", "Администратор с таким логином уже есть")
        admin = Admin(login=login, password_hash=hash_password(password), failed_attempts=0)
        db.add(admin)
        db.flush()
        audit.record(db, admin.id, "admin_created", login=login)
    return admin


def authenticate(db: Session, login: str, password: str, *, max_attempts: int, lock_minutes: int) -> Admin:
    """Проверяет логин и пароль.

    После max_attempts неудачных попыток подряд вход блокируется на lock_minutes минут. Ошибка
    выбрасывается после завершения транзакции, чтобы счетчик попыток сохранился и при отказе.
    """
    now = clock.now_dt()
    error: LoginError | None = None
    with db.begin():
        admin = db.scalar(select(Admin).where(Admin.login == login.strip()).with_for_update())
        if admin is None:
            _verify(_DUMMY_HASH, password)
            error = LoginError("invalid_credentials", "Неверный логин или пароль")
        elif admin.locked_until and admin.locked_until > now:
            audit.record(db, admin.id, "login_locked")
            error = LoginError("locked", "Вход временно заблокирован после серии неудачных попыток, повторите позже")
        elif not _verify(admin.password_hash, password):
            admin.failed_attempts += 1
            if admin.failed_attempts >= max_attempts:
                admin.failed_attempts = 0
                admin.locked_until = now + timedelta(minutes=lock_minutes)
                audit.record(db, admin.id, "login_blocked", minutes=lock_minutes)
            else:
                audit.record(db, admin.id, "login_failed")
            error = LoginError("invalid_credentials", "Неверный логин или пароль")
        else:
            admin.failed_attempts = 0
            admin.locked_until = None
            if _hasher.check_needs_rehash(admin.password_hash):
                admin.password_hash = hash_password(password)
            audit.record(db, admin.id, "login")
    if error:
        raise error
    return admin


def _verify(password_hash: str, password: str) -> bool:
    try:
        return _hasher.verify(password_hash, password)
    except (VerificationError, InvalidHashError):
        return False
