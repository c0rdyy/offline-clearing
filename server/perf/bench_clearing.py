"""Замер: клиринг для 1000 участников и 100 000 транзакций (06_Требования_MVP.md, п. 3.4, ≤ 60 с).

    BENCH_DATABASE_URL=postgresql+psycopg://.../clearing_bench python server/perf/bench_clearing.py

Клиринг не проверяет подписи (они проверены при синхронизации), поэтому
транзакции загружаются в базу напрямую командой COPY со случайными подписями.
Цепочки seq, cumulative и prev_hash у плательщиков согласованы.
"""

from __future__ import annotations

import os
import random
import uuid
from datetime import datetime, timedelta, timezone

from common import bench_url, fresh_database, timer
from sqlalchemy import create_engine, func, select

PARTICIPANTS = int(os.environ.get("BENCH_PARTICIPANTS", 1000))
TRANSACTIONS = int(os.environ.get("BENCH_TRANSACTIONS", 100_000))


def main() -> None:
    url = bench_url()
    fresh_database(url)

    from app.db import models as m
    from app.db.session import make_session_factory
    from app.services import clearing

    engine = create_engine(url)
    rng = random.Random(42)
    now = datetime.now(timezone.utc)
    ids = [uuid.UUID(int=rng.getrandbits(128), version=4) for _ in range(PARTICIPANTS)]
    results: dict[str, float] = {}

    with timer(results, "Подготовка данных"):
        raw = engine.raw_connection()
        try:
            with raw.cursor() as cur:
                with cur.copy("COPY participants (id, name, public_key, status) FROM STDIN") as copy:
                    for i, pid in enumerate(ids):
                        copy.write_row((pid, f"Участник {i}", b"\x04" + rng.randbytes(64), "active"))
                with cur.copy("COPY accounts (id, participant_id, kind, balance, reserved, cleared_paid) FROM STDIN") as copy:
                    for pid in ids:
                        copy.write_row((uuid.uuid4(), pid, "participant", 0, 10**10, 0))
                with cur.copy("COPY certificates (serial, participant_id, spend_cap, valid_from, valid_until, raw) FROM STDIN") as copy:
                    for serial, pid in enumerate(ids, start=1):
                        copy.write_row((serial, pid, 10**10, now, now + timedelta(days=7), rng.randbytes(174)))
                cur.execute("SELECT setval('certificates_serial_seq', %s)", (PARTICIPANTS,))
                state = {pid: (0, 0, bytes(32)) for pid in ids}  # seq, cumulative, prev_hash
                with cur.copy("COPY transactions (tx_hash, body_hash, tx_id, payer_id, payee_id, amount, cumulative, seq, "
                              "prev_hash, created_at, cert_serial, raw, first_submitted_by, received_at) FROM STDIN") as copy:
                    for _ in range(TRANSACTIONS):
                        payer_i, payee_i = rng.sample(range(PARTICIPANTS), 2)
                        payer, payee = ids[payer_i], ids[payee_i]
                        seq, cumulative, prev = state[payer]
                        amount = rng.randint(1, 100_000)
                        tx_hash = rng.randbytes(32)
                        state[payer] = (seq + 1, cumulative + amount, tx_hash)
                        copy.write_row((tx_hash, rng.randbytes(32), uuid.uuid4(), payer, payee, amount,
                                        cumulative + amount, seq + 1, prev, now, payer_i + 1, rng.randbytes(177),
                                        payee, now))
            raw.commit()
        finally:
            raw.close()

    factory = make_session_factory(engine)
    with factory() as db:
        with timer(results, f"Клиринг: {PARTICIPANTS} участников, {TRANSACTIONS} транзакций"):
            run = clearing.run_clearing(db, None)
        assert run.tx_count == TRANSACTIONS
        positions = db.scalar(select(func.count()).select_from(m.ClearingPosition).where(m.ClearingPosition.run_id == run.id))
        transfers = db.scalar(select(func.count()).select_from(m.ClearingTransfer).where(m.ClearingTransfer.run_id == run.id))
        net_sum = db.scalar(select(func.sum(m.ClearingPosition.net)).where(m.ClearingPosition.run_id == run.id))
    print(f"Позиций: {positions}, итоговых переводов: {transfers}, сумма нетто-позиций: {net_sum}")
    for name, seconds in results.items():
        line = f"{name}: {seconds:.2f} с"
        if name.startswith("Клиринг"):
            line += f" (требование ≤ 60 с: {'выполнено' if seconds <= 60 else 'НЕ выполнено'})"
        print(line)


if __name__ == "__main__":
    main()
