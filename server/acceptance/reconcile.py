"""Сверка остатков после клиринга с ручным расчетом.

Правила расчета (docs/04_Клиринг.md, раздел 3):

- позиция участника равна сумме полученных платежей минус сумма отправленных;
- положительная позиция зачисляется на свободный остаток;
- отрицательная списывается из резерва, затем со свободного остатка, а недостающую сумму
  покрывает оператор;
- предел трат равен cleared_paid + reserved, где cleared_paid растет на сумму отправленных
  платежей.

Проверка платежей между устройствами:

    python -m acceptance.reconcile snapshot --node https://<адрес> --ca deploy/secrets/ca.crt --out before.json
    ... платежи и синхронизация на устройствах ...
    python -m acceptance.reconcile check --node https://<адрес> --ca deploy/secrets/ca.crt --before before.json \\
        --run-clearing --pay "iPhone>Mac:150" --pay "Mac>iPhone:40" --pay "iPhone>Mac:25,50"

Участники в --pay указываются по имени, как в веб-интерфейсе администратора. Пароль
администратора берется из OC_ADMIN_PASSWORD или запрашивается.
"""

from __future__ import annotations

import argparse
import getpass
import json
import os
import sys
import uuid
from dataclasses import dataclass

from .node import AccountRow, Admin, Http


@dataclass
class Expected:
    """Ожидаемое состояние счета после клиринга."""

    paid: int
    received: int
    net: int
    balance: int
    reserved: int
    cleared_paid: int
    operator: int = 0  # сколько покрыл оператор

    @property
    def spend_cap(self) -> int:
        return self.cleared_paid + self.reserved


def manual_calculation(before: dict[uuid.UUID, AccountRow], payments: list[tuple[uuid.UUID, uuid.UUID, int]]
                       ) -> dict[uuid.UUID, Expected]:
    """Рассчитывает остатки после клиринга по прежним остаткам и списку платежей."""
    paid: dict[uuid.UUID, int] = {}
    received: dict[uuid.UUID, int] = {}
    for payer, payee, amount in payments:
        paid[payer] = paid.get(payer, 0) + amount
        received[payee] = received.get(payee, 0) + amount
    result = {}
    for pid in sorted(set(paid) | set(received), key=str):
        b = before[pid]
        p, r = paid.get(pid, 0), received.get(pid, 0)
        net = r - p
        balance, reserved, operator = b.balance, b.reserved, 0
        if net > 0:
            balance += net
        elif net < 0:
            from_reserve = min(reserved, -net)
            from_balance = min(balance, -net - from_reserve)
            operator = -net - from_reserve - from_balance
            reserved -= from_reserve
            balance -= from_balance
        result[pid] = Expected(p, r, net, balance, reserved, b.cleared_paid + p, operator)
    return result


def rub(kopecks: int) -> str:
    sign = "−" if kopecks < 0 else ""
    r, k = divmod(abs(kopecks), 100)
    return f"{sign}{r:,}".replace(",", " ") + f",{k:02d}"


def compare(before: dict[uuid.UUID, AccountRow], after: dict[uuid.UUID, AccountRow],
            expected: dict[uuid.UUID, Expected]) -> tuple[bool, str]:
    """Сравнивает расчет с остатками на узле. Возвращает результат и таблицу в Markdown."""
    lines = [
        "| Участник | paid | received | net | Резерв до | Резерв: расчет / факт | Счет до | Счет: расчет / факт "
        "| Исполнено: расчет / факт | Предел после | Совпадает |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|:---:|",
    ]
    ok = True
    for pid, e in sorted(expected.items(), key=lambda kv: after[kv[0]].name):
        b, a = before[pid], after[pid]
        match = (a.balance, a.reserved, a.cleared_paid) == (e.balance, e.reserved, e.cleared_paid)
        ok &= match
        lines.append(
            f"| {a.name} | {rub(e.paid)} | {rub(e.received)} | {rub(e.net)} | {rub(b.reserved)} "
            f"| {rub(e.reserved)} / {rub(a.reserved)} | {rub(b.balance)} | {rub(e.balance)} / {rub(a.balance)} "
            f"| {rub(e.cleared_paid)} / {rub(a.cleared_paid)} | {rub(e.spend_cap)} | {'да' if match else '**НЕТ**'} |"
        )
    # Счета остальных участников измениться не должны.
    for pid, a in after.items():
        if pid in expected or pid not in before:
            continue
        b = before[pid]
        if (a.balance, a.reserved, a.cleared_paid) != (b.balance, b.reserved, b.cleared_paid):
            ok = False
            lines.append(f"| {a.name} | — | — | — | {rub(b.reserved)} | — / {rub(a.reserved)} | {rub(b.balance)} "
                         f"| — / {rub(a.balance)} | — / {rub(a.cleared_paid)} | — | **НЕТ: счет изменился** |")
    return ok, "\n".join(lines)


def parse_amount(text: str) -> int:
    rub_part, _, kop = text.replace(" ", "").replace(".", ",").partition(",")
    return int(rub_part) * 100 + int((kop or "0").ljust(2, "0")[:2])


def parse_payment(spec: str, by_name: dict[str, uuid.UUID]) -> tuple[uuid.UUID, uuid.UUID, int]:
    """Разбирает платеж вида «плательщик>получатель:сумма»."""
    route, _, amount = spec.rpartition(":")
    payer, _, payee = route.partition(">")
    for name in (payer, payee):
        if name.strip() not in by_name:
            raise SystemExit(f"Участник «{name.strip()}» не найден; есть: {', '.join(by_name)}")
    return by_name[payer.strip()], by_name[payee.strip()], parse_amount(amount)


def _rows_to_json(rows: dict[uuid.UUID, AccountRow]) -> dict:
    return {str(k): v.__dict__ | {"participant_id": str(k)} for k, v in rows.items()}


def _rows_from_json(data: dict) -> dict[uuid.UUID, AccountRow]:
    return {uuid.UUID(k): AccountRow(**(v | {"participant_id": uuid.UUID(k)})) for k, v in data.items()}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m acceptance.reconcile")
    sub = parser.add_subparsers(dest="cmd", required=True)
    for name in ("snapshot", "check"):
        p = sub.add_parser(name)
        p.add_argument("--node", required=True, help="адрес узла, например https://192.168.1.10")
        p.add_argument("--ca", help="сертификат CA узла (deploy/secrets/ca.crt)")
        p.add_argument("--login", default="admin")
    sub.choices["snapshot"].add_argument("--out", default="before.json")
    check = sub.choices["check"]
    check.add_argument("--before", required=True)
    check.add_argument("--pay", action="append", default=[], help='"Плательщик>Получатель:сумма в рублях"')
    check.add_argument("--run-clearing", action="store_true", help="запустить сеанс клиринга перед сверкой")
    check.add_argument("--out", help="сохранить таблицу в файл Markdown")
    args = parser.parse_args(argv)

    password = os.environ.get("OC_ADMIN_PASSWORD") or getpass.getpass("Пароль администратора: ")
    admin = Admin(Http(args.node, args.ca), args.login, password)

    if args.cmd == "snapshot":
        rows = admin.accounts()
        with open(args.out, "w") as f:
            json.dump(_rows_to_json(rows), f, ensure_ascii=False, indent=1)
        for r in rows.values():
            print(f"{r.name:24} счет {rub(r.balance):>12}  резерв {rub(r.reserved):>12}  исполнено {rub(r.cleared_paid):>12}")
        print(f"Сохранено: {args.out}")
        return 0

    with open(args.before) as f:
        before = _rows_from_json(json.load(f))
    by_name = {r.name: pid for pid, r in before.items()}
    payments = [parse_payment(s, by_name) for s in args.pay]
    if args.run_clearing:
        run_id, _ = admin.run_clearing()
        print(f"Сеанс клиринга № {run_id} выполнен")
    after = admin.accounts()
    ok, table = compare(before, after, manual_calculation(before, payments))
    print(table)
    print("\nОстатки совпадают с ручным расчетом" if ok else "\nЕСТЬ РАСХОЖДЕНИЯ")
    if args.out:
        with open(args.out, "w") as f:
            f.write(table + "\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
