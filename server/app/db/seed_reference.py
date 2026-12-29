"""Справочные данные, которые создает первая миграция.

Тесты восстанавливают их после очистки таблиц.
"""

from __future__ import annotations

from sqlalchemy import text


def restore(conn) -> None:
    """Добавляет справочные данные в пустую базу."""
    conn.execute(text(
        "INSERT INTO accounts (id, participant_id, kind, balance, reserved, cleared_paid) "
        "VALUES (gen_random_uuid(), NULL, 'operator_compensation', 0, 0, 0)"
    ))
    conn.execute(text("INSERT INTO settings (key, value) VALUES ('cert_validity_days', '7')"))
    conn.execute(text("ALTER SEQUENCE certificates_serial_seq RESTART WITH 1"))
