"""Команды обслуживания узла.

    python -m app.cli create-admin LOGIN    создать администратора (пароль запрашивается
                                            или берется из переменной ADMIN_PASSWORD)
    python -m app.cli grant-app-role ROLE   выдать учетной записи приложения минимальные права
                                            (выполняется владельцем схемы после миграций)
"""

from __future__ import annotations

import argparse
import getpass
import os
import sys

from .config import database_url_from_env
from .db.session import make_engine, make_session_factory
from .services import admins
from .services.errors import ServiceError


# Таблицы, в которые приложение только добавляет записи: историю движения
# средств и журнал действий администратора нельзя исправить задним числом (У15).
APPEND_ONLY = ("ledger_entries", "admin_audit_log")

# Единственная таблица, где приложение удаляет строки: планировщик чистит
# использованные и истекшие одноразовые вызовы (docs/10, п. 6.1, решение В8).
DELETABLE = ("challenges",)


def grant_app_role(conn, role: str) -> None:
    """Минимальные права: чтение, добавление и изменение строк; удаление только
    в challenges; без изменения схемы; история и журнал действий — только добавление."""
    from sqlalchemy import text

    if not role.replace("_", "").isalnum():
        raise ValueError("недопустимое имя роли")
    statements = [
        f"REVOKE ALL ON ALL TABLES IN SCHEMA public FROM {role}",
        f"GRANT USAGE ON SCHEMA public TO {role}",
        f"GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO {role}",
        f"GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO {role}",
        f"REVOKE UPDATE ON {', '.join(APPEND_ONLY)} FROM {role}",
        f"GRANT DELETE ON {', '.join(DELETABLE)} TO {role}",
        f"REVOKE ALL ON alembic_version FROM {role}",
        f"GRANT SELECT ON alembic_version TO {role}",
    ]
    for statement in statements:
        conn.execute(text(statement))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m app.cli")
    sub = parser.add_subparsers(dest="command", required=True)
    create = sub.add_parser("create-admin", help="создать администратора")
    create.add_argument("login")
    grant = sub.add_parser("grant-app-role", help="права учетной записи приложения")
    grant.add_argument("role")
    args = parser.parse_args(argv)

    if args.command == "grant-app-role":
        engine = make_engine(database_url_from_env())
        with engine.begin() as conn:
            grant_app_role(conn, args.role)
        print(f"Права для {args.role} выданы")
        return 0

    if args.command == "create-admin":
        password = os.environ.get("ADMIN_PASSWORD")
        if not password:
            password = getpass.getpass("Пароль: ")
            if password != getpass.getpass("Повторите пароль: "):
                print("Пароли не совпадают", file=sys.stderr)
                return 1
        factory = make_session_factory(make_engine(database_url_from_env()))
        try:
            with factory() as db:
                admins.create_admin(db, args.login, password)
        except ServiceError as exc:
            print(exc.message, file=sys.stderr)
            return 1
        print(f"Администратор {args.login} создан")
    return 0


if __name__ == "__main__":
    sys.exit(main())
