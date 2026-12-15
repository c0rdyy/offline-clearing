"""Шаблоны Jinja2 и форматирование значений для веб-интерфейса администратора."""

from __future__ import annotations

from datetime import datetime
from pathlib import Path

from fastapi import Request
from fastapi.templating import Jinja2Templates

from ..formatting import money

templates = Jinja2Templates(directory=str(Path(__file__).parent / "templates"))


def dt(value: datetime | None) -> str:
    return value.strftime("%d.%m.%Y %H:%M:%S UTC") if value else "—"


def node_dt(value: datetime | str | None, tz) -> str:
    """Время во времени узла (NODE_TZ), для расписания клиринга."""
    if not value:
        return "—"
    if isinstance(value, str):
        value = datetime.fromisoformat(value)
    return value.astimezone(tz).strftime("%d.%m.%Y %H:%M")


def short_hex(value: bytes | None, length: int = 12) -> str:
    return value.hex()[:length] if value else "—"


templates.env.filters.update(money=money, dt=dt, node_dt=node_dt, short_hex=short_hex)

STATUS_LABELS = {"pending": "ожидает регистрации", "active": "активен", "suspended": "приостановлен"}
VIOLATION_LABELS = {
    "double_spend": "повторное расходование",
    "chain_break": "разрыв цепочки",
    "cap_exceeded": "превышение предела",
    "tx_id_reuse": "повтор tx_id",
}
LEDGER_LABELS = {
    "deposit": "зачисление",
    "reserve": "резервирование",
    "clearing_debit": "клиринг: списание из резерва",
    "clearing_credit": "клиринг: зачисление",
    "violation_balance_debit": "покрытие нарушения со счета",
    "compensation": "возмещение оператором",
}
templates.env.globals.update(STATUS_LABELS=STATUS_LABELS, VIOLATION_LABELS=VIOLATION_LABELS, LEDGER_LABELS=LEDGER_LABELS)


def render(request: Request, name: str, session=None, status_code: int = 200, **context):
    context.update(admin=session.admin if session else None, csrf_token=session.csrf_token if session else None)
    response = templates.TemplateResponse(request, name, context, status_code=status_code)
    response.headers["Cache-Control"] = "no-store"
    return response


class AmountError(ValueError):
    pass


def parse_rubles(text: str) -> int:
    """«1 234,56» или «1234.56» → 123456 копеек."""
    cleaned = text.replace(" ", "").replace(" ", "").replace(" ", "").replace(",", ".").replace("₽", "")
    if not cleaned:
        raise AmountError("Укажите сумму")
    whole, _, frac = cleaned.partition(".")
    if not whole.isdigit() or (frac and (not frac.isdigit() or len(frac) > 2)):
        raise AmountError("Сумма указывается в рублях, не более двух знаков после запятой")
    return int(whole) * 100 + int(frac.ljust(2, "0") if frac else 0)
