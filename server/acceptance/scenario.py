"""Полный сценарий на запущенном узле: платежи без сети, синхронизация, клиринг, сверка.

    python -m acceptance.scenario --node http://127.0.0.1:8000 [--ca ca.crt] [--out d1.md]

Платежи и резервы взяты из примера в docs/04_Клиринг.md, раздел 3. Перед сценарием проводится
клиринг, чтобы в следующий сеанс попали только эти платежи.
"""

from __future__ import annotations

import argparse
import os
import sys
import time

from .node import Admin, Device, Http
from .reconcile import compare, manual_calculation, rub

RUB = 100


def run(node_url: str, ca: str | None, password: str, tag: str | None = None) -> tuple[bool, str]:
    http = Http(node_url, ca)
    admin = Admin(http, "admin", password)
    admin.run_clearing()  # исполняем то, что накопилось до сценария
    tag = time.strftime("%H%M%S") if tag is None else tag
    out: list[str] = []

    devices = {}
    for letter, reserve in (("A", 1000), ("B", 500), ("C", 500)):
        name = f"D1-{letter}" + (f"-{tag}" if tag else "")
        _, code = admin.create_participant(name, reserve * RUB)
        dev = Device(name, http)
        resp = dev.register(code, reserve * RUB)
        assert resp.status == 200, resp.text
        devices[letter] = dev
    a, b, c = devices["A"], devices["B"], devices["C"]
    out.append("Участники зарегистрированы, резерв = начальному зачислению, свободные счета пусты.\n")

    out.append("| № | Платеж | Плательщик: seq / cumulative | Получатель: проверки п. 4.2 | Длина QR-кода |")
    out.append("|---|---|---|---|---:|")
    plan = [(a, b, 500), (b, c, 300), (c, a, 200), (a, c, 100)]
    payments = []
    for i, (payer, payee, amount) in enumerate(plan, 1):
        tx_qr = payer.pay(payee.payee_qr, amount * RUB)
        tx = payee.accept(tx_qr)
        payments.append((payer.participant_id, payee.participant_id, amount * RUB))
        out.append(f"| {i} | {payer.name[3]} → {payee.name[3]} {amount} ₽ | {tx.seq} / {rub(tx.cumulative)} "
                   f"| пройдены, запись № {payee.journal[-1].index} | {len(tx_qr)} |")

    before = admin.accounts()
    out.append("\n**Синхронизация** (каждая транзакция приходит на узел дважды: от плательщика и от получателя)\n")
    out.append("| Устройство | Записей журнала | Новых транзакций | Дубликатов | Отклонено | Время ответа, с |")
    out.append("|---|---:|---:|---:|---:|---:|")
    for dev in (a, b, c):
        [resp] = dev.sync_all()
        body = resp.json()
        assert resp.status == 200 and not body["rejected"], resp.text
        out.append(f"| {dev.name[3]} | {len(dev.journal)} | {body['stored']} | {body['duplicates']} "
                   f"| {len(body['rejected'])} | {resp.elapsed:.3f} |")

    run_id, page = admin.run_clearing()
    after = admin.accounts()
    expected = manual_calculation(before, payments)
    ok, table = compare(before, after, expected)
    transfers = page.split("<h2>Итоговые переводы</h2>")[1].count("<tr>") - 1
    out.append(f"\n**Клиринг:** сеанс № {run_id}, 4 транзакции заменены {transfers} итоговыми переводами.\n")
    out.append(table)

    # Отчет о клиринге участники получают при следующей синхронизации.
    reports = []
    for dev in (a, b, c):
        [resp] = dev.sync_all()
        rep = resp.json()["clearing_report"]
        reports.append(rep is not None and rep["run_id"] == run_id
                       and rep["reserved"] == after[dev.participant_id].reserved
                       and len(rep["cleared_tx_hashes"]) == sum(dev.participant_id in p[:2] for p in payments))
    out.append(f"\nОтчет о клиринге получили все три участника при следующей синхронизации: "
               f"{'да' if all(reports) else 'НЕТ'}.")
    ok &= all(reports)
    out.append(f"\n**Итог D1 (программные клиенты): {'остатки совпадают с ручным расчетом' if ok else 'ЕСТЬ РАСХОЖДЕНИЯ'}.**")
    return ok, "\n".join(out)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m acceptance.scenario")
    parser.add_argument("--node", default="http://127.0.0.1:8000")
    parser.add_argument("--ca")
    parser.add_argument("--out")
    parser.add_argument("--tag", help="суффикс имен участников (по умолчанию время; пустая строка — без суффикса)")
    args = parser.parse_args(argv)
    ok, text = run(args.node, args.ca, os.environ.get("OC_ADMIN_PASSWORD") or input("Пароль администратора: "), args.tag)
    print(text)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text + "\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
