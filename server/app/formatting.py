"""Форматирование сумм для сообщений пользователю и страниц администратора."""

from __future__ import annotations


def money(kopecks: int | None) -> str:
    """12345 → «123,45 ₽» с разделением тысяч."""
    if kopecks is None:
        return "—"
    sign = "−" if kopecks < 0 else ""
    rub, kop = divmod(abs(kopecks), 100)
    return f"{sign}{rub:,}".replace(",", " ") + f",{kop:02d} ₽"
