"""Заполнение узла данными для демонстрации.

    docker compose exec api python -m app.seed [--clearing]

Создает участников со счетами, проводит между ними платежи и синхронизирует журналы.
Один из участников, Дмитрий, отдает платеж с одним номером двум получателям, чтобы
показать обработку нарушения. С ключом --clearing сразу проводит клиринг.

Ключи участников не сохраняются, поэтому работать от их имени в приложении нельзя.
"""

from __future__ import annotations

import argparse
import sys
import uuid

from sqlalchemy import func, select

from protocol import crypto
from protocol.formats import Certificate as ProtoCertificate
from protocol.formats import JournalEntry, Transaction
from protocol.payment import create_payment

from . import clock
from .config import load_settings
from .db import models as m
from .db.session import make_engine, make_session_factory
from .services import clearing, participants, registration, sync

RUB = 100


class SeedDevice:
    """Устройство участника: ключ, сертификат и журнал."""

    def __init__(self, name: str):
        self.name = name
        self.key = crypto.generate_private_key()
        self.participant_id: uuid.UUID | None = None
        self.cert: ProtoCertificate | None = None
        self.sent: list[Transaction] = []
        self.journal: list[JournalEntry] = []
        self.synced = -1

    def pay(self, payee: "SeedDevice", amount: int, *, fork: bool = False) -> Transaction:
        """Создает платеж. Если задан fork, повторяет номер прошлого платежа, то есть нарушает
        правила."""
        last = None if fork else (self.sent[-1] if self.sent else None)
        tx = create_payment(self.key, self.cert, last, payee_id=payee.participant_id, amount=amount, now=clock.now_ts())
        self.sent.append(tx)
        self._record("out", tx.to_bytes())
        payee._record("in", tx.to_bytes(), self.cert.to_bytes())
        return tx

    def _record(self, direction, raw, cert=None):
        prev = self.journal[-1] if self.journal else None
        self.journal.append(JournalEntry.append(prev, direction, raw, clock.now_ts(), cert))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m app.seed")
    parser.add_argument("--clearing", action="store_true", help="запустить клиринг после платежей")
    parser.add_argument("--force", action="store_true", help="добавить данные, даже если участники уже есть")
    args = parser.parse_args(argv)

    settings = load_settings()
    factory = make_session_factory(make_engine(settings.database_url))
    with factory() as db:
        if db.scalar(select(func.count()).select_from(m.Participant)) and not args.force:
            print("В базе уже есть участники. Повторный запуск: --force", file=sys.stderr)
            return 1
        db.rollback()

        people = {
            "Алиса": (5_000 * RUB, 2_000 * RUB),
            "Борис": (3_000 * RUB, 1_000 * RUB),
            "Вера": (2_000 * RUB, 1_000 * RUB),
            "Дмитрий": (350 * RUB, 300 * RUB),
        }
        devices: dict[str, SeedDevice] = {}
        for name, (deposit, reserve) in people.items():
            created = participants.create_participant(db, None, name, deposit)
            device = SeedDevice(name)
            result = registration.register(
                db, settings.node_key, code=created.registration_code,
                public_key=crypto.public_key_bytes(device.key), reserve_amount=reserve,
            )
            device.participant_id = result.participant.id
            device.cert = ProtoCertificate.from_bytes(result.certificate.raw)
            devices[name] = device
            print(f"Участник {name}: счет {deposit // RUB} ₽, резерв {reserve // RUB} ₽")

        # Пример из docs/04_Клиринг.md, п. 2.5, суммы в рублях.
        a, b, c, d = (devices[n] for n in ("Алиса", "Борис", "Вера", "Дмитрий"))
        a.pay(b, 500 * RUB)
        b.pay(c, 300 * RUB)
        c.pay(a, 200 * RUB)
        a.pay(c, 100 * RUB)
        # Нарушение: Дмитрий отдает платеж с одним номером и Борису, и Вере.
        d.pay(b, 300 * RUB)
        d.pay(c, 300 * RUB, fork=True)

        for device in devices.values():
            new = device.journal[device.synced + 1:]
            entries = [sync.EntryData(e.index, e.direction, e.tx, e.entry_hash, e.recorded_at, e.payer_certificate) for e in new]
            result = sync.sync(db, settings.node_key, participant_id=device.participant_id,
                               from_index=device.synced + 1, entries=entries)
            device.synced = result.receipt.entry_count - 1
            found = f", выявлено нарушений: {len(result.new_violations)}" if result.new_violations else ""
            print(f"Синхронизация {device.name}: записей {len(entries)}, новых транзакций {result.stored}{found}")

        if args.clearing:
            run = clearing.run_clearing(db, None)
            print(f"Клиринг: сеанс {run.id}, исполнено транзакций {run.tx_count}")
    print("Готово. Откройте веб-интерфейс администратора: /admin/")
    return 0


if __name__ == "__main__":
    sys.exit(main())
