"""Шаблоны Jinja2 и представление значений в панели оператора."""

from __future__ import annotations

import uuid
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

from fastapi import Request
from fastapi.templating import Jinja2Templates
from jinja2 import pass_context
from markupsafe import Markup

from .. import clock
from ..db.models import AdminAuditLog, ParticipantStatus
from ..formatting import money
from ..services import node_settings
from ..services.queries import ParticipantCard

templates = Jinja2Templates(directory=str(Path(__file__).parent / "templates"))

# --- Подписи -----------------------------------------------------------------

STATUS_LABELS = {"pending": "Ожидает регистрации", "active": "Активен", "suspended": "Приостановлен"}
RUN_STATUS_LABELS = {"running": "Выполняется", "finished": "Завершён"}
VIOLATION_LABELS = {
    "double_spend": "Повторное расходование",
    "chain_break": "Разрыв цепочки",
    "cap_exceeded": "Превышение предела",
    "tx_id_reuse": "Повтор идентификатора платежа",
}
VIOLATION_NOTES = {
    "double_spend": "Подписаны две разные записи с одним номером платежа.",
    "chain_break": "Запись не продолжает предыдущую запись участника.",
    "cap_exceeded": "Сумма платежей больше предела сертификата.",
    "tx_id_reuse": "Один идентификатор указан в разных платежах.",
}
LEDGER_LABELS = {
    "deposit": "Зачисление",
    "reserve": "Пополнение резерва",
    "clearing_debit": "Клиринг: списание из резерва",
    "clearing_credit": "Клиринг: зачисление",
    "violation_balance_debit": "Покрытие нарушения со счёта",
    "compensation": "Возмещение оператором",
}
ACTION_LABELS = {
    "participant_created": "Создание участника",
    "registration_code_issued": "Новый код регистрации",
    "deposit": "Зачисление",
    "participant_suspended": "Приостановка участника",
    "participant_resumed": "Возобновление участника",
    "clearing_run": "Запуск клиринга",
    "clearing_failed": "Клиринг не выполнен",
    "settings_changed": "Изменение настроек",
    "admin_created": "Создание оператора",
    "login": "Вход",
    "login_failed": "Неверный пароль",
    "login_blocked": "Блокировка входа",
    "login_locked": "Попытка входа во время блокировки",
}
SETTING_LABELS = {
    node_settings.CERT_VALIDITY_DAYS: "Срок сертификата",
    node_settings.CLEARING_SCHEDULE: "Расписание клиринга",
}
MONTHS = ("янв.", "февр.", "мар.", "апр.", "мая", "июн.", "июл.", "авг.", "сент.", "окт.", "нояб.", "дек.")

# --- Фильтры -----------------------------------------------------------------


def rub(kopecks: int | None) -> str:
    """Сумма в рублях; копейки показываются, только если они есть."""
    text = money(kopecks)
    head, sep, tail = text.rpartition(",00")
    return head + tail if sep else text


def rub_signed(kopecks: int) -> str:
    return f"+{rub(kopecks)}" if kopecks > 0 else rub(kopecks)


def short_code(participant_id: uuid.UUID) -> str:
    """Код участника, который видит и плательщик в приложении."""
    return participant_id.hex[:4].upper()


def short_hash(value: bytes | None) -> str:
    return f"{value.hex()[:4]}…{value.hex()[-4:]}" if value else "—"


def plural(count: int, one: str, few: str, many: str) -> str:
    """Число со словом в нужной форме: 1 операция, 2 операции, 5 операций."""
    if count % 10 == 1 and count % 100 != 11:
        word = one
    elif count % 10 in (2, 3, 4) and count % 100 not in (12, 13, 14):
        word = few
    else:
        word = many
    return f"{count} {word}"


def capfirst(text: str) -> str:
    return text[:1].upper() + text[1:]


@pass_context
def time(context, value: datetime | str | None) -> str | Markup:
    """Время в часовом поясе узла; точное значение с секундами видно в подсказке."""
    if not value:
        return "—"
    if isinstance(value, str):
        value = datetime.fromisoformat(value)
    tz = context["tz"]
    local = value.astimezone(tz)
    text = f"{local.day} {MONTHS[local.month - 1]}, {local:%H:%M}"
    if local.year != clock.now_dt().astimezone(tz).year:
        text = f"{local.day} {MONTHS[local.month - 1]} {local.year}, {local:%H:%M}"
    return Markup('<time datetime="{}" title="{}">{}</time>').format(
        local.isoformat(), f"{local:%d.%m.%Y %H:%M:%S} ({tz})", text
    )


templates.env.filters.update(
    rub=rub, rub_signed=rub_signed, short_code=short_code, short_hash=short_hash,
    plural=plural, capfirst=capfirst, time=time,
)
templates.env.globals.update(
    STATUS_LABELS=STATUS_LABELS, RUN_STATUS_LABELS=RUN_STATUS_LABELS, VIOLATION_LABELS=VIOLATION_LABELS,
    VIOLATION_NOTES=VIOLATION_NOTES, LEDGER_LABELS=LEDGER_LABELS,
)


def render(request: Request, name: str, session=None, status_code: int = 200, **context):
    context.update(
        admin=session.admin if session else None,
        csrf_token=session.csrf_token if session else None,
        tz=request.app.state.settings.node_tz,
    )
    response = templates.TemplateResponse(request, name, context, status_code=status_code)
    response.headers["Cache-Control"] = "no-store"
    return response


# --- Данные для страниц ------------------------------------------------------


def payment_state(card: ParticipantCard) -> str:
    """Может ли участник сейчас платить без сети."""
    if card.participant.status == ParticipantStatus.suspended:
        return "Приостановлена"
    if not card.certificates:
        return "Недоступна"
    return "Доступна" if card.certificates[0].valid_until > clock.now_dt() else "Сертификат истёк"


@dataclass
class AuditRow:
    """Запись журнала действий: что сделано, с кем или с чем и подробности."""

    created_at: datetime
    login: str | None
    action: str
    title: str
    note: str = ""
    participant_id: uuid.UUID | None = None
    run_id: int | None = None
    subject: str = ""


def audit_row(entry: AdminAuditLog, login: str | None) -> AuditRow:
    details = entry.details
    row = AuditRow(entry.created_at, login, entry.action, ACTION_LABELS.get(entry.action, entry.action))
    if "participant_id" in details:
        row.participant_id = uuid.UUID(details["participant_id"])
    row.run_id = details.get("run_id")

    match entry.action:
        case "participant_created":
            row.note = f"Начальный остаток {rub(details.get('initial_deposit'))}"
        case "deposit":
            row.note = f"{rub(details.get('amount'))}, свободно стало {rub(details.get('balance_after'))}"
        case "participant_suspended":
            row.note = details.get("reason", "")
        case "participant_resumed" if details.get("violations"):
            row.note = f"Нарушений у участника: {details['violations']}"
        case "clearing_run":
            row.note = f"{plural(details.get('tx_count', 0), 'операция', 'операции', 'операций')}, {rub(details.get('total_amount'))}"
            if details.get("trigger") == "scheduled":
                row.note += ", по расписанию"
        case "clearing_failed":
            row.subject = f"Попытка {details['attempt']}"
            row.note = details["error"]
        case "settings_changed":
            row.subject = SETTING_LABELS.get(details["key"], details["key"])
            row.note = f"{setting_text(details['key'], details['old'])} → {setting_text(details['key'], details['new'])}"
        case "admin_created":
            row.subject = details["login"]
        case "login_blocked":
            row.note = f"На {plural(details['minutes'], 'минуту', 'минуты', 'минут')}"
    return row


def setting_text(key: str, value) -> str:
    """Значение настройки словами; None означает, что действовало значение по умолчанию."""
    if value is None:
        return "по умолчанию"
    if key == node_settings.CLEARING_SCHEDULE:
        return node_settings.parse_schedule(value).human
    if key == node_settings.CERT_VALIDITY_DAYS:
        return plural(value, "день", "дня", "дней")
    return str(value)


# --- Ввод суммы --------------------------------------------------------------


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
