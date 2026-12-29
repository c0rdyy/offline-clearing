"""Проверка на Python платежа, который подписало приложение.

Приложение («Служебное», экран «Ключ устройства») подписывает пробный платеж
и показывает строку вида `node=<hex> qr=<Base64URL>`. Скрипт выполняет над ним
все проверки получателя, в том числе строгую проверку подписи.

Запуск из корня репозитория:
    python3 client/tools/verify_payment.py 'node=04… qr=Ag…'

Без аргументов скрипт берет строку из буфера обмена macOS или из стандартного ввода.
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from protocol import crypto  # noqa: E402
from protocol.formats import TransactionCode  # noqa: E402
from protocol.verify import ReceiverJournal, Rejected, verify_incoming  # noqa: E402


def parse(text: str) -> tuple[bytes, str]:
    fields = dict(part.split("=", 1) for part in text.split() if "=" in part)
    if "node" not in fields or "qr" not in fields:
        raise SystemExit("ожидается строка вида 'node=<hex> qr=<Base64URL>'")
    return bytes.fromhex(fields["node"]), fields["qr"]


def main() -> int:
    text = " ".join(sys.argv[1:])
    if not text and sys.platform == "darwin":
        text = subprocess.run(["pbpaste"], capture_output=True, text=True).stdout
    node_public_key, qr = parse(text or sys.stdin.read())
    code = TransactionCode.from_qr(qr)
    tx, cert = code.transaction, code.certificate
    print(f"Открытый ключ участника: {cert.public_key.hex()}")
    print(f"Транзакция: seq={tx.seq}, amount={tx.amount}, tx_hash={tx.tx_hash.hex()}")
    print(f"Подпись r‖s: {tx.signature.hex()}")
    print(f"Малый s: {'да' if crypto.is_low_s(tx.signature) else 'НЕТ'}")
    try:
        verify_incoming(qr, node_public_key=node_public_key, own_id=tx.payee_id, now=tx.created_at,
                        journal=ReceiverJournal())
    except Rejected as exc:
        print(f"FAIL: проверка {exc.check} ({exc.code}): {exc.message}")
        return 1
    print("OK: подпись ключа устройства и платеж прошли все проверки эталона на Python")
    return 0


if __name__ == "__main__":
    sys.exit(main())
