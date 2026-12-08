"""Команды обслуживания узла.

    python -m app.cli create-admin LOGIN    создать администратора (пароль запрашивается
                                            или берется из переменной ADMIN_PASSWORD)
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


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m app.cli")
    sub = parser.add_subparsers(dest="command", required=True)
    create = sub.add_parser("create-admin", help="создать администратора")
    create.add_argument("login")
    args = parser.parse_args(argv)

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
