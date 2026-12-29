"""Настройки узла.

Секреты читаются из файлов, которые Docker монтирует в /run/secrets, поэтому не попадают
ни в образ, ни в базу. Путь к каждому секрету можно изменить переменной с окончанием _FILE.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from urllib.parse import quote
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec

SECRETS_DIR = Path("/run/secrets")


DEFAULT_NODE_TZ = "Europe/Moscow"


class ConfigError(RuntimeError):
    """Настройка узла отсутствует или задана неверно."""

    pass


@dataclass(frozen=True)
class Settings:
    """Настройки, с которыми запущен узел."""

    database_url: str
    node_key: ec.EllipticCurvePrivateKey
    jwt_secret: bytes
    cookie_secure: bool = True
    # После скольких неудачных попыток вход блокируется и на сколько минут.
    login_max_attempts: int = 5
    login_lock_minutes: int = 15
    admin_session_minutes: int = 60
    # Часовой пояс, в котором задается расписание клиринга.
    node_tz: ZoneInfo = field(default_factory=lambda: ZoneInfo(DEFAULT_NODE_TZ))


def _read_secret(env_name: str, default_name: str) -> bytes:
    path = Path(os.environ.get(env_name, SECRETS_DIR / default_name))
    try:
        data = path.read_bytes()
    except OSError as exc:
        raise ConfigError(f"не найден секрет {path} (переменная {env_name})") from exc
    if not data.strip():
        raise ConfigError(f"секрет {path} пуст")
    return data


def load_node_key(pem: bytes) -> ec.EllipticCurvePrivateKey:
    """Читает закрытый ключ узла из PEM."""
    key = serialization.load_pem_private_key(pem, password=None)
    if not isinstance(key, ec.EllipticCurvePrivateKey) or key.curve.name != "secp256r1":
        raise ConfigError("ключ узла должен быть ключом ECDSA P-256")
    return key


def database_url_from_env() -> str:
    """Возвращает адрес базы из DATABASE_URL.

    Если переменная не задана, собирает адрес из DB_HOST, DB_PORT, DB_NAME, DB_USER и секрета
    db_password.
    """
    if url := os.environ.get("DATABASE_URL"):
        return url
    password = _read_secret("DB_PASSWORD_FILE", "db_password").decode().strip()
    host = os.environ.get("DB_HOST", "postgres")
    port = os.environ.get("DB_PORT", "5432")
    name = os.environ.get("DB_NAME", "clearing")
    user = os.environ.get("DB_USER", "clearing_app")
    return f"postgresql+psycopg://{quote(user)}:{quote(password, safe='')}@{host}:{port}/{name}"


def node_timezone() -> ZoneInfo:
    """Возвращает часовой пояс узла из переменной NODE_TZ, по умолчанию Europe/Moscow."""
    name = os.environ.get("NODE_TZ", DEFAULT_NODE_TZ)
    try:
        return ZoneInfo(name)
    except (ZoneInfoNotFoundError, ValueError) as exc:
        raise ConfigError(f"неизвестный часовой пояс NODE_TZ={name}") from exc


def load_settings() -> Settings:
    return Settings(
        database_url=database_url_from_env(),
        node_key=load_node_key(_read_secret("NODE_KEY_FILE", "node_key.pem")),
        jwt_secret=_read_secret("JWT_SECRET_FILE", "jwt_secret").strip(),
        cookie_secure=os.environ.get("COOKIE_SECURE", "1") != "0",
        node_tz=node_timezone(),
    )
