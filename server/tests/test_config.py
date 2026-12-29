"""Запуск узла: секреты из файлов, адрес базы, часовой пояс, команды обслуживания, цикл планировщика."""

import threading

import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from sqlalchemy import select

from app import cli, config
from app.db.models import Admin
from app.scheduler import TickResult, run_forever


def pem(curve) -> bytes:
    return ec.generate_private_key(curve).private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())


@pytest.fixture
def secrets(tmp_path, monkeypatch):
    """Папка секретов вместо /run/secrets с рабочими значениями."""
    for name in ("DATABASE_URL", "DB_HOST", "DB_PORT", "DB_NAME", "DB_USER", "NODE_TZ", "COOKIE_SECURE",
                 "DB_PASSWORD_FILE", "NODE_KEY_FILE", "JWT_SECRET_FILE"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setattr(config, "SECRETS_DIR", tmp_path)
    (tmp_path / "node_key.pem").write_bytes(pem(ec.SECP256R1()))
    (tmp_path / "jwt_secret").write_bytes(b"secret-from-file\n")
    (tmp_path / "db_password").write_bytes(b"p@ss/word\n")
    return tmp_path


def test_settings_from_files(secrets, monkeypatch):
    monkeypatch.setenv("NODE_TZ", "Asia/Tokyo")
    settings = config.load_settings()
    assert settings.jwt_secret == b"secret-from-file"
    assert settings.database_url == "postgresql+psycopg://clearing_app:p%40ss%2Fword@postgres:5432/clearing"
    assert settings.cookie_secure is True
    assert settings.node_tz.key == "Asia/Tokyo"


@pytest.mark.parametrize("name", ["node_key.pem", "jwt_secret", "db_password"])
@pytest.mark.parametrize("content", [None, b" \n"])
def test_missing_or_empty_secret_stops_start(secrets, name, content):
    (secrets / name).unlink() if content is None else (secrets / name).write_bytes(content)
    with pytest.raises(config.ConfigError, match="секрет"):
        config.load_settings()


def test_node_key_of_other_curve_rejected(secrets):
    (secrets / "node_key.pem").write_bytes(pem(ec.SECP384R1()))
    with pytest.raises(config.ConfigError, match="P-256"):
        config.load_settings()


def test_unknown_time_zone_rejected(secrets, monkeypatch):
    monkeypatch.setenv("NODE_TZ", "Mars/Olympus")
    with pytest.raises(config.ConfigError, match="NODE_TZ"):
        config.load_settings()


def test_create_admin_with_different_passwords(app_database_url, db, monkeypatch, capsys):
    monkeypatch.setenv("DATABASE_URL", app_database_url)
    monkeypatch.delenv("ADMIN_PASSWORD", raising=False)
    answers = iter(["first password 1", "second password 2"])
    monkeypatch.setattr(cli.getpass, "getpass", lambda prompt: next(answers))
    assert cli.main(["create-admin", "operator"]) == 1
    assert "Пароли не совпадают" in capsys.readouterr().err
    assert db.scalar(select(Admin)) is None


def test_role_name_is_checked():
    with pytest.raises(ValueError):
        cli.grant_app_role(None, "app; DROP TABLE accounts")


def test_scheduler_loop_survives_failed_check():
    stop = threading.Event()

    class Flaky:
        calls = 0

        def tick(self):
            self.calls += 1
            if self.calls == 1:
                raise RuntimeError("база недоступна")
            stop.set()
            return TickResult("off")

    scheduler = Flaky()
    run_forever(scheduler, stop, every=0.01)
    assert scheduler.calls == 2
