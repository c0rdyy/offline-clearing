"""Этап D2: замеры времени на запущенном узле и эталоне протокола (06_Требования_MVP.md, п. 3.4).

    python -m acceptance.timing --node http://127.0.0.1:8000 [--ca ca.crt] [--runs 3] [--out d2.md]

- Формирование и подписание транзакции и проверка получателем — эталон на Python
  с программным ключом, для сравнения с замерами на устройствах (Secure Enclave).
- Прием и проверка журнала из 1000 транзакций — по сети через REST API запущенного
  узла (в docker compose: через nginx и HTTPS), пакетами по 500 записей, как клиент.
- Клиринг 1000 участников × 100 000 транзакций — отдельный замер server/perf/bench_clearing.py
  (нужна пустая база), здесь не повторяется.
"""

from __future__ import annotations

import argparse
import os
import statistics
import sys
import time

from protocol.formats import TransactionCode
from protocol.payment import create_payment
from protocol.verify import ReceiverJournal, verify_incoming

from .node import Admin, Device, Http

N_JOURNAL = 1000


def protocol_ops(device: Device, payee: Device, n: int = 200) -> dict[str, list[float]]:
    sign, verify = [], []
    now = int(time.time())
    last = None
    for _ in range(n):
        t0 = time.perf_counter()
        tx = create_payment(device.key, device.cert, last, payee_id=payee.participant_id, amount=1, now=now)
        qr = TransactionCode(tx, device.cert).to_qr()
        t1 = time.perf_counter()
        verify_incoming(qr, node_public_key=payee.node_public_key, own_id=payee.participant_id, now=now,
                        journal=ReceiverJournal())
        t2 = time.perf_counter()
        sign.append(t1 - t0)
        verify.append(t2 - t1)
        last = tx
    return {"sign": sign, "verify": verify}


def journal_sync(admin: Admin, http: Http, tag: str) -> tuple[float, float]:
    """Плательщик присылает 1000 новых исходящих, получатель — те же 1000 входящих (дубликаты)."""
    devs = []
    for role in ("payer", "payee"):
        name = f"D2-{role}-{tag}"
        _, code = admin.create_participant(name, 10**9)
        dev = Device(name, http)
        assert dev.register(code, 10**8).status == 200
        devs.append(dev)
    payer, payee = devs
    now = int(time.time())
    for _ in range(N_JOURNAL):
        payer.pay(payee.payee_qr, 100, now)
        payee.record("in", payer.sent[-1].to_bytes(), now, payer.cert.to_bytes())
    times = []
    for dev in (payer, payee):
        t0 = time.perf_counter()
        responses = dev.sync_all()
        times.append(time.perf_counter() - t0)
        assert all(r.status == 200 and not r.json()["rejected"] for r in responses)
        assert dev.synced_up_to == N_JOURNAL - 1
    return times[0], times[1]


def fmt(seconds: float) -> str:
    return f"{seconds * 1000:.2f}".replace(".", ",")


def run(node_url: str, ca: str | None, password: str, runs: int) -> str:
    http = Http(node_url, ca)
    admin = Admin(http, "admin", password)
    tag = time.strftime("%H%M%S")

    payer_out, payee_in = [], []
    for i in range(runs):
        a, b = journal_sync(admin, http, f"{tag}-{i}")
        payer_out.append(a)
        payee_in.append(b)

    _, code1 = admin.create_participant(f"D2-ops-a-{tag}", 10**9)
    _, code2 = admin.create_participant(f"D2-ops-b-{tag}", 10**9)
    a, b = Device("a", http), Device("b", http)
    a.register(code1, 10**8)
    b.register(code2, 10**8)
    ops = protocol_ops(a, b)

    def row(op, req, values, limit, how):
        med, mx = statistics.median(values), max(values)
        return f"| {op} | {req} | {fmt(med)} | {fmt(mx)} | {how} | {'выполнено' if mx <= limit else '**НЕТ**'} |"

    lines = [
        "| Операция | Требование ТЗ | Медиана, мс | Максимум, мс | Как измерено | Итог |",
        "|---|---|---:|---:|---|:---:|",
        row("Формирование и подписание транзакции (эталон, программный ключ)", "≤ 1 с", ops["sign"], 1,
            f"{len(ops['sign'])} платежей, create_payment + QR-код"),
        row("Проверка транзакции получателем (эталон)", "≤ 1 с", ops["verify"], 1,
            f"{len(ops['verify'])} проверок, 9 проверок п. 4.2"),
        row(f"Прием и проверка журнала из {N_JOURNAL} новых транзакций", "≤ 10 с", payer_out, 10,
            f"{runs} прогона, REST API по сети, 2 пакета по 500"),
        row(f"Прием журнала из {N_JOURNAL} входящих, все уже известны узлу", "≤ 10 с", payee_in, 10,
            f"{runs} прогона, REST API по сети"),
    ]
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m acceptance.timing")
    parser.add_argument("--node", default="http://127.0.0.1:8000")
    parser.add_argument("--ca")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--out")
    args = parser.parse_args(argv)
    text = run(args.node, args.ca, os.environ.get("OC_ADMIN_PASSWORD") or input("Пароль администратора: "), args.runs)
    print(text)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text + "\n")
    return 0 if "**НЕТ**" not in text else 1


if __name__ == "__main__":
    sys.exit(main())
