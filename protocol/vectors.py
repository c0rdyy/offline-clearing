"""Генерация общих тестовых векторов для Python и Swift (T-3).

Запуск из корня репозитория:  python -m protocol.vectors [папка]
По умолчанию файлы пишутся в test-vectors/. Генерация детерминирована:
ключи выводятся из фиксированных строк, подписи по RFC 6979, поэтому
повторный запуск дает те же байты.

Соглашения JSON: байты — строки hex в нижнем регистре, UUID — каноническая
строка, время и суммы — целые числа.
"""

from __future__ import annotations

import json
import sys
import uuid
from dataclasses import replace
from pathlib import Path

from . import crypto
from .certificates import issue_certificate
from .formats import (
    Certificate,
    FormatError,
    JournalEntry,
    PayeeCode,
    Transaction,
    TransactionCode,
    b64url_encode,
    short_code,
)
from .payment import PaymentError, create_payment
from .verify import (
    CLOCK_SKEW,
    JournalChainError,
    ReceiverJournal,
    Rejected,
    detect_violations,
    verify_incoming,
    verify_journal_chain,
)

FORMAT_VERSION = 1
DEFAULT_DIR = Path(__file__).resolve().parent.parent / "test-vectors"

T0 = 1_765_000_000  # 2025-12-06 05:46:40 UTC
HOUR = 3600
DAY = 24 * HOUR


def _key(label: str):
    scalar = int.from_bytes(crypto.sha256(b"offline-clearing test key " + label.encode()), "big")
    return crypto.private_key_from_int(scalar % (crypto.CURVE_ORDER - 1) + 1)


def _uuid(label: str) -> uuid.UUID:
    return uuid.UUID(bytes=crypto.sha256(label.encode())[:16], version=4)


def _sign(key, message: bytes) -> bytes:
    return crypto.sign(key, message, deterministic=True)


def _resign(tx: Transaction, key, **changes) -> Transaction:
    t = replace(tx, **changes)
    return t.with_signature(_sign(key, t.body()))


def _cert_json(c: Certificate) -> dict:
    return {
        "version": c.version,
        "serial": c.serial,
        "participant_id": str(c.participant_id),
        "public_key": c.public_key.hex(),
        "spend_cap": c.spend_cap,
        "valid_from": c.valid_from,
        "valid_until": c.valid_until,
        "signature": c.signature.hex(),
        "body": c.body().hex(),
        "raw": c.to_bytes().hex(),
    }


def _tx_json(t: Transaction) -> dict:
    return {
        "version": t.version,
        "tx_id": str(t.tx_id),
        "payer_id": str(t.payer_id),
        "payee_id": str(t.payee_id),
        "amount": t.amount,
        "seq": t.seq,
        "cumulative": t.cumulative,
        "prev_hash": t.prev_hash.hex(),
        "created_at": t.created_at,
        "cert_serial": t.cert_serial,
        "signature": t.signature.hex(),
        "body": t.body().hex(),
        "raw": t.to_bytes().hex(),
        "tx_hash": t.tx_hash.hex(),
    }


class _Fixture:
    """Узел и участники A (плательщик), B и C (получатели)."""

    def __init__(self):
        self.node = _key("node")
        self.node_pub = crypto.public_key_bytes(self.node)
        self.keys = {name: _key(name) for name in ("A", "B", "C")}
        self.ids = {name: _uuid("participant " + name) for name in ("A", "B", "C")}
        self.certs = {}
        for serial, name in enumerate(("A", "B", "C"), start=1):
            self.certs[name] = issue_certificate(
                self.node,
                serial=serial,
                participant_id=self.ids[name],
                public_key=crypto.public_key_bytes(self.keys[name]),
                spend_cap=100_000,
                valid_from=T0,
                deterministic=True,
            )

    def pay(self, last, payee: str, amount: int, n: int, now: int = T0 + HOUR, payer: str = "A", cert=None):
        return create_payment(
            self.keys[payer],
            cert or self.certs[payer],
            last,
            payee_id=self.ids[payee],
            amount=amount,
            now=now,
            tx_id=_uuid(f"tx {payer} {n}"),
            deterministic=True,
        )


def build() -> dict[str, dict]:
    f = _Fixture()
    return {
        "keys.json": _keys(f),
        "crypto.json": _crypto(f),
        "formats.json": _formats(f),
        "payment.json": _payment(f),
        "receiver.json": _receiver(f),
        "node.json": _node(f),
    }


# --- keys.json ---------------------------------------------------------------

def _keys(f: _Fixture) -> dict:
    def k(key):
        return {
            "private_scalar": crypto.private_key_to_int(key).to_bytes(32, "big").hex(),
            "public_key": crypto.public_key_bytes(key).hex(),
        }

    return {
        "description": "Ключи и сертификаты участников, общие для всех файлов векторов",
        "node": k(f.node),
        "participants": {
            name: {"id": str(f.ids[name]), **k(f.keys[name]), "certificate": _cert_json(f.certs[name])}
            for name in f.keys
        },
    }


# --- crypto.json -------------------------------------------------------------

def _crypto(f: _Fixture) -> dict:
    key = f.keys["A"]
    pub = crypto.public_key_bytes(key).hex()
    cases = []
    for msg in (b"", b"abc", bytes(range(113))):
        sig = _sign(key, msg)
        r, s = crypto.split_raw(sig)
        high = r.to_bytes(32, "big") + (crypto.CURVE_ORDER - s).to_bytes(32, "big")
        cases.append({
            "message": msg.hex(),
            "sha256": crypto.sha256(msg).hex(),
            "public_key": pub,
            "signature": sig.hex(),
            "der": crypto.raw_to_der(sig).hex(),
            "valid": True,
        })
        cases.append({
            "message": msg.hex(),
            "public_key": pub,
            "signature": high.hex(),
            "normalized": sig.hex(),
            "valid": False,
            "reason": "high_s",
        })
        cases.append({
            "message": (msg + b"\x00").hex(),
            "public_key": pub,
            "signature": sig.hex(),
            "valid": False,
            "reason": "message_changed",
        })
    cases.append({
        "message": b"abc".hex(),
        "public_key": crypto.public_key_bytes(f.keys["B"]).hex(),
        "signature": _sign(key, b"abc").hex(),
        "valid": False,
        "reason": "other_key",
    })
    return {
        "description": "ECDSA P-256 / SHA-256, подпись r‖s. Подписи с s > n/2 должны отклоняться, "
        "собственные подписи приводятся к s ≤ n/2 (normalized).",
        "curve_order": f"{crypto.CURVE_ORDER:064x}",
        "half_order": f"{crypto.HALF_ORDER:064x}",
        "signatures": cases,
    }


# --- formats.json ------------------------------------------------------------

def _formats(f: _Fixture) -> dict:
    t1 = f.pay(None, "B", 15_000, 1)
    t2 = f.pay(t1, "C", 2_550, 2)
    cert_a = f.certs["A"]

    payee_codes = []
    for name, display in (("B", "Кофейня «Утро»"), ("C", "Ivan P."), ("B", "x" * 32)):
        code = PayeeCode(f.ids[name], display)
        payee_codes.append({
            "payee_id": str(code.payee_id),
            "name": code.name,
            "short_code": code.short_code,
            "bytes": code.to_bytes().hex(),
            "qr": code.to_qr(),
        })

    tx_codes = []
    for t in (t1, t2):
        code = TransactionCode(t, cert_a)
        tx_codes.append({"tx_hash": t.tx_hash.hex(), "bytes": code.to_bytes().hex(), "qr": code.to_qr()})

    raw_cert, raw_tx = cert_a.to_bytes(), t1.to_bytes()
    raw_code = TransactionCode(t1, cert_a).to_bytes()
    invalid = [
        {"kind": "certificate", "case": "too_short", "bytes": raw_cert[:-1].hex()},
        {"kind": "certificate", "case": "version_2", "bytes": (b"\x02" + raw_cert[1:]).hex()},
        {"kind": "transaction", "case": "too_long", "bytes": (raw_tx + b"\x00").hex()},
        {"kind": "transaction", "case": "version_0", "bytes": (b"\x00" + raw_tx[1:]).hex()},
        {"kind": "transaction", "case": "amount_above_int64",
         "bytes": (raw_tx[:49] + (2**63).to_bytes(8, "big") + raw_tx[57:]).hex()},
        {"kind": "transaction", "case": "seq_0", "bytes": (raw_tx[:57] + bytes(4) + raw_tx[61:]).hex()},
        {"kind": "transaction_code", "case": "payee_type", "bytes": (b"\x01" + raw_code[1:]).hex()},
        {"kind": "transaction_code", "case": "truncated", "bytes": raw_code[:-1].hex()},
        {"kind": "payee_code", "case": "name_33_bytes", "bytes": (b"\x01" + f.ids["B"].bytes + b"x" * 33).hex()},
        {"kind": "payee_code", "case": "empty_name", "bytes": (b"\x01" + f.ids["B"].bytes).hex()},
        {"kind": "payee_code", "case": "bad_utf8", "bytes": (b"\x01" + f.ids["B"].bytes + b"\xff").hex()},
    ]
    for case in invalid:  # убедиться, что эталон действительно их отвергает
        _expect_format_error(case["kind"], bytes.fromhex(case["bytes"]))

    entries, prev = [], None
    for i, (direction, t) in enumerate((("out", t1), ("in", t2), ("out", t2))):
        prev = JournalEntry.append(prev, direction, t.to_bytes(), T0 + HOUR + i)
        entries.append({
            "index": prev.index,
            "direction": direction,
            "tx_hash": prev.tx_hash.hex(),
            "recorded_at": prev.recorded_at,
            "entry_hash": prev.entry_hash.hex(),
        })

    return {
        "description": "Двоичные форматы: сертификат 174 байта, транзакция 177 байт, QR-коды, entry_hash. "
        "QR: 0x01 — код получателя, 0x02 — код транзакции; Base64URL без '='. "
        "entry_hash = SHA-256(prev ‖ направление (0x01 out, 0x02 in) ‖ tx_hash ‖ recorded_at u64), "
        "у первой записи prev = 32 нулевых байта.",
        "sizes": {"certificate": 174, "transaction": 177, "transaction_code": 352, "qr_max_bytes": 1024},
        "certificates": [_cert_json(c) for c in f.certs.values()],
        "transactions": [_tx_json(t1), _tx_json(t2)],
        "payee_codes": payee_codes,
        "transaction_codes": tx_codes,
        "invalid": invalid,
        "journal": entries,
        "short_codes": [{"id": str(f.ids[n]), "short_code": short_code(f.ids[n])} for n in f.ids],
    }


def _expect_format_error(kind: str, data: bytes) -> None:
    parser = {
        "certificate": Certificate.from_bytes,
        "transaction": Transaction.from_bytes,
        "transaction_code": TransactionCode.from_bytes,
        "payee_code": PayeeCode.from_bytes,
    }[kind]
    try:
        parser(data)
    except FormatError:
        return
    raise AssertionError(f"эталон принял неверную запись {kind}")


# --- payment.json ------------------------------------------------------------

def _payment(f: _Fixture) -> dict:
    t1 = f.pay(None, "B", 60_000, 1)
    t2 = f.pay(t1, "C", 40_000, 2)
    cases = [
        {"name": "first_payment", "last_tx": None, "payee": "B", "amount": 60_000,
         "now": T0 + HOUR, "tx_id": str(t1.tx_id), "expected": _tx_json(t1)},
        {"name": "second_payment_to_limit", "last_tx": t1.to_bytes().hex(), "payee": "C", "amount": 40_000,
         "now": T0 + HOUR, "tx_id": str(t2.tx_id), "expected": _tx_json(t2)},
    ]
    for name, last, amount, now, code in (
        ("limit_exceeded", t2, 1, T0 + HOUR, "limit_exceeded"),
        ("limit_exceeded_first", None, 100_001, T0 + HOUR, "limit_exceeded"),
        ("certificate_expired", None, 100, f.certs["A"].valid_until + 1, "certificate_expired"),
        ("certificate_not_yet_valid", None, 100, T0 - 1, "certificate_not_yet_valid"),
        ("zero_amount", None, 0, T0 + HOUR, "invalid_amount"),
    ):
        try:
            f.pay(last, "B", amount, 99, now=now)
        except PaymentError as exc:
            assert exc.code == code
        else:
            raise AssertionError(name)
        cases.append({"name": name, "last_tx": last.to_bytes().hex() if last else None, "payee": "B",
                      "amount": amount, "now": now, "tx_id": str(_uuid("tx A 99")), "error": code})
    return {
        "description": "Оформление платежа участником A (п. 4.1). Сертификат A — в keys.json. "
        "Подпись в expected детерминирована (RFC 6979); Swift сравнивает body и проверяет подпись.",
        "payer": "A",
        "certificate": f.certs["A"].to_bytes().hex(),
        "cases": cases,
    }


# --- receiver.json -----------------------------------------------------------

def _receiver(f: _Fixture) -> dict:
    a = f.certs["A"]
    now = T0 + 2 * HOUR
    t1 = f.pay(None, "B", 1_000, 1)
    t2 = f.pay(t1, "B", 2_000, 2)
    t3_to_c = f.pay(t2, "C", 500, 3)
    t4 = f.pay(t3_to_c, "B", 700, 4)
    rogue = _key("rogue node")
    fake_cert = a.with_signature(_sign(rogue, a.body()))
    raised_cap = replace(a, spend_cap=10**9)

    def code(tx, cert=a):
        return TransactionCode(tx, cert).to_bytes()

    hist_t1 = [t1]
    cases = [
        ("accept_first", code(t1), [], now),
        ("accept_next_in_chain", code(t2), hist_t1, now),
        ("accept_after_gap", code(t4), [t1, t2], now),
        ("accept_within_clock_skew", code(t1), [], a.valid_until + CLOCK_SKEW),
        ("1_truncated", code(t1)[:-1], [], now),
        ("1_unknown_version", code(t1)[:1] + b"\x02" + code(t1)[2:], [], now),
        ("2_certificate_from_other_node", code(t1, fake_cert), [], now),
        ("2_certificate_cap_raised", code(t1, raised_cap), [], now),
        ("3_certificate_of_other_participant", code(t1, f.certs["C"]), [], now),
        ("4_expired_now", code(t1), [], a.valid_until + CLOCK_SKEW + 1),
        ("4_created_at_before_validity", code(_resign(t1, f.keys["A"], created_at=T0 - CLOCK_SKEW - 1)), [], now),
        ("5_amount_changed", code(replace(t1, amount=999)), [], now),
        ("5_signed_by_other_key", code(_resign(t1, f.keys["C"])), [], now),
        ("6_payee_is_other", code(t3_to_c), [], now),
        ("7_zero_amount", code(_resign(t1, f.keys["A"], amount=0, cumulative=0)), [], now),
        ("7_amount_above_cumulative", code(_resign(t1, f.keys["A"], amount=2_000)), [], now),
        ("7_cumulative_above_cap", code(_resign(t1, f.keys["A"], cumulative=a.spend_cap + 1)), [], now),
        ("8_duplicate", code(t1), hist_t1, now),
        ("9_seq_not_increasing", code(_resign(t1, f.keys["A"], tx_id=_uuid("tx A other"))), hist_t1, now),
        ("9_prev_hash_mismatch", code(_resign(t2, f.keys["A"], prev_hash=bytes(32))), hist_t1, now),
        ("9_cumulative_mismatch", code(_resign(t2, f.keys["A"], cumulative=2_000)), hist_t1, now),
        ("9_first_seen_seq1_cumulative_mismatch", code(_resign(t1, f.keys["A"], cumulative=1_500)), [], now),
        ("9_first_seen_cumulative_too_small", code(_resign(t4, f.keys["A"], cumulative=700)), [], now),
        ("9_cumulative_not_grown_over_gap",
         code(_resign(t4, f.keys["A"], cumulative=t2.cumulative + t4.amount)), [t1, t2], now),
    ]
    out = []
    for name, payload, history, at in cases:
        journal = ReceiverJournal()
        for tx in history:
            journal.record(tx)
        case = {
            "name": name,
            "now": at,
            "journal": [tx.to_bytes().hex() for tx in history],
            "qr": b64url_encode(payload),
        }
        try:
            verify_incoming(payload, node_public_key=f.node_pub, own_id=f.ids["B"], now=at, journal=journal)
            case["expected"] = {"result": "accept"}
        except Rejected as exc:
            case["expected"] = {"result": "reject", "check": exc.check, "code": exc.code}
        expected_check = name.split("_")[0]
        if expected_check.isdigit():
            assert case["expected"].get("check") == int(expected_check), (name, case["expected"])
        else:
            assert case["expected"]["result"] == "accept", (name, case["expected"])
        out.append(case)
    return {
        "description": "Проверки получателя B (п. 4.2). journal — ранее принятые транзакции (raw hex), "
        "из них берутся tx_id и последняя транзакция каждого плательщика. "
        "Проверки выполняются по порядку 1–9; expected.check — номер первой несработавшей. "
        "Проверка 9 без предыдущих платежей плательщика: при seq = 1 prev_hash нулевой и "
        "cumulative = amount, при seq > 1 cumulative ≥ amount + seq − 1. После предыдущего "
        "платежа: соседний номер точно продолжает его, через пропуск "
        "cumulative ≥ last.cumulative + amount + (seq − last.seq − 1).",
        "node_public_key": f.node_pub.hex(),
        "own_id": str(f.ids["B"]),
        "clock_skew": CLOCK_SKEW,
        "cases": out,
    }


# --- node.json ---------------------------------------------------------------

def _node(f: _Fixture) -> dict:
    t1 = f.pay(None, "B", 1_000, 1)
    t2 = f.pay(t1, "B", 2_000, 2)
    t2x = f.pay(t1, "C", 2_000, 22)
    t3 = f.pay(t2, "C", 3_000, 3)
    certs = list(f.certs.values())

    def case(name, txs):
        violations = detect_violations(txs, {c.serial: c for c in certs})
        return {
            "name": name,
            "transactions": [t.to_bytes().hex() for t in txs],
            "expected": [
                {"kind": v.kind, "payer_id": str(v.payer_id), "seq": v.seq,
                 "evidence": sorted(t.tx_hash.hex() for t in v.evidence)}
                for v in violations
            ],
        }

    violations = [
        case("honest", [t1, t2, t3]),
        case("duplicate_record", [t1, t2, Transaction.from_bytes(t2.to_bytes())]),
        case("gap", [t1, t3]),
        case("gap_cumulative_not_grown", [t1, _resign(t3, f.keys["A"], cumulative=t1.cumulative + t3.amount)]),
        case("first_known_cumulative_too_small", [_resign(t3, f.keys["A"], cumulative=t3.amount)]),
        case("tx_id_reuse", [t1, _resign(t2, f.keys["A"], tx_id=t1.tx_id)]),
        case("double_spend", [t1, t2, t2x]),
        case("chain_break_prev_hash", [t1, _resign(t2, f.keys["A"], prev_hash=bytes(32))]),
        case("chain_break_cumulative", [t1, _resign(t2, f.keys["A"], cumulative=2_000)]),
        case("chain_break_first", [_resign(t1, f.keys["A"], cumulative=5_000)]),
        case("cap_exceeded", [t1, _resign(t2, f.keys["A"], amount=99_500, cumulative=100_500)]),
    ]

    entries, prev = [], None
    for i, t in enumerate((t1, t2, t3)):
        prev = JournalEntry.append(prev, "out", t.to_bytes(), T0 + HOUR + i)
        entries.append(prev)

    def jcase(name, items, prev_hash=bytes(32), first_index=0):
        try:
            last = verify_journal_chain(items, prev_entry_hash=prev_hash, first_index=first_index)
            expected = {"result": "ok", "last_entry_hash": last.hex()}
        except JournalChainError as exc:
            expected = {"result": "error", "index": exc.index}
        return {
            "name": name,
            "prev_entry_hash": prev_hash.hex(),
            "first_index": first_index,
            "entries": [
                {"index": e.index, "direction": e.direction, "tx": e.tx.hex(),
                 "recorded_at": e.recorded_at, "entry_hash": e.entry_hash.hex()}
                for e in items
            ],
            "expected": expected,
        }

    journal = [
        jcase("full", entries),
        jcase("resume_after_0", entries[1:], entries[0].entry_hash, 1),
        jcase("entry_deleted", [entries[0], entries[2]]),
        jcase("entry_changed", [entries[0], replace(entries[1], tx=t2x.to_bytes()), entries[2]]),
        jcase("wrong_resume_point", entries[1:], bytes(32), 1),
    ]
    return {
        "description": "Проверки узла (п. 4.3) и цепочки записей журнала. Сертификаты — в keys.json. "
        "Дубликаты исключаются по телу транзакции (без подписи), не по tx_id. Виды нарушений: "
        "double_spend, chain_break (в том числе рост cumulative через пропуск номера меньше "
        "amount + число пропущенных), cap_exceeded, tx_id_reuse.",
        "violations": violations,
        "journal_chains": journal,
    }


def write(directory: Path = DEFAULT_DIR) -> list[Path]:
    directory.mkdir(parents=True, exist_ok=True)
    paths = []
    for name, data in build().items():
        path = directory / name
        data = {"format_version": FORMAT_VERSION, **data}
        path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        paths.append(path)
    return paths


if __name__ == "__main__":
    target = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_DIR
    for p in write(target):
        print(p)
