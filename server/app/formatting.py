"""Вывод денежных сумм в сообщениях и на страницах администратора."""

from __future__ import annotations


def money(kopecks: int | None) -> str:
    """Форматирует сумму в копейках, например 12345 как «123,45 ₽»."""
    if kopecks is None:
        return "—"
    sign = "−" if kopecks < 0 else ""
    rub, kop = divmod(abs(kopecks), 100)
    return f"{sign}{rub:,}".replace(",", " ") + f",{kop:02d} ₽"
