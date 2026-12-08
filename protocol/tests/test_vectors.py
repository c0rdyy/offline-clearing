"""Тестовые векторы из test-vectors/ проходят проверку эталоном на Python (A7).

Тесты читают JSON так же, как его будет читать XCTest: только из файлов,
без доступа к закрытым объектам генератора.
"""

import json
import uuid
from pathlib import Path

import pytest

from protocol import crypto, vectors
from protocol.formats import (
    Certificate,
    FormatError,
    JournalEntry,
    PayeeCode,
    Transaction,
    TransactionCode,
    b64url_decode,
    entry_hash,
    short_code,
)
from protocol.payment import PaymentError, create_payment
from protocol.verify import (
    JournalChainError,
    ReceiverJournal,
    Rejected,
    detect_violations,
    verify_incoming,
    verify_journal_chain,
)

DIR = Path(__file__).resolve().parents[2] / "test-vectors"
FILES = ["keys.json", "crypto.json", "formats.json", "payment.json", "receiver.json", "node.json"]


def load(name):
    return json.loads((DIR / name).read_text(encoding="utf-8"))


def h(s):
    return bytes.fromhex(s)


@pytest.fixture(scope="module")
def keys():
    return load("keys.json")


def test_files_are_up_to_date(tmp_path):
    """Файлы в репозитории совпадают с результатом генератора."""
    vectors.write(tmp_path)
    for name in FILES:
        assert (tmp_path / name).read_text(encoding="utf-8") == (DIR / name).read_text(encoding="utf-8"), name


def test_keys(keys):
    for k in [keys["node"], *keys["participants"].values()]:
        key = crypto.private_key_from_int(int(k["private_scalar"], 16))
        assert crypto.public_key_bytes(key).hex() == k["public_key"]
    node_pub = h(keys["node"]["public_key"])
    for p in keys["participants"].values():
        cert = Certificate.from_bytes(h(p["certificate"]["raw"]))
        assert str(cert.participant_id) == p["id"]
        assert crypto.verify(node_pub, cert.body(), cert.signature)


def test_crypto():
    data = load("crypto.json")
    assert int(data["curve_order"], 16) == crypto.CURVE_ORDER
    for case in data["signatures"]:
        msg, sig = h(case["message"]), h(case["signature"])
        assert crypto.verify(h(case["public_key"]), msg, sig) == case["valid"], case
        if "sha256" in case:
            assert crypto.sha256(msg).hex() == case["sha256"]
        if "der" in case:
            assert crypto.raw_to_der(sig).hex() == case["der"]
            assert crypto.der_to_raw(h(case["der"])) == sig
        if "normalized" in case:
            assert crypto.normalize_low_s(sig).hex() == case["normalized"]


def test_formats():
    data = load("formats.json")
    for c in data["certificates"]:
        cert = Certificate.from_bytes(h(c["raw"]))
        assert len(h(c["raw"])) == data["sizes"]["certificate"]
        assert cert.body().hex() == c["body"] and cert.to_bytes().hex() == c["raw"]
        assert (cert.serial, str(cert.participant_id), cert.public_key.hex(), cert.spend_cap,
                cert.valid_from, cert.valid_until) == (c["serial"], c["participant_id"], c["public_key"],
                                                       c["spend_cap"], c["valid_from"], c["valid_until"])
    for t in data["transactions"]:
        tx = Transaction.from_bytes(h(t["raw"]))
        assert len(h(t["raw"])) == data["sizes"]["transaction"]
        assert tx.body().hex() == t["body"] and tx.tx_hash.hex() == t["tx_hash"]
        rebuilt = Transaction(
            tx_id=uuid.UUID(t["tx_id"]), payer_id=uuid.UUID(t["payer_id"]), payee_id=uuid.UUID(t["payee_id"]),
            amount=t["amount"], seq=t["seq"], cumulative=t["cumulative"], prev_hash=h(t["prev_hash"]),
            created_at=t["created_at"], cert_serial=t["cert_serial"], signature=h(t["signature"]),
        )
        assert rebuilt == tx
    for p in data["payee_codes"]:
        code = PayeeCode.from_qr(p["qr"])
        assert (str(code.payee_id), code.name, code.short_code) == (p["payee_id"], p["name"], p["short_code"])
        assert code.to_bytes().hex() == p["bytes"]
    for c in data["transaction_codes"]:
        assert b64url_decode(c["qr"]).hex() == c["bytes"]
        code = TransactionCode.from_qr(c["qr"])
        assert code.transaction.tx_hash.hex() == c["tx_hash"]
        assert len(c["qr"]) <= data["sizes"]["qr_max_bytes"]
        assert len(h(c["bytes"])) == data["sizes"]["transaction_code"]
    parsers = {"certificate": Certificate, "transaction": Transaction,
               "transaction_code": TransactionCode, "payee_code": PayeeCode}
    for c in data["invalid"]:
        with pytest.raises(FormatError):
            parsers[c["kind"]].from_bytes(h(c["bytes"]))
    prev = bytes(32)
    for e in data["journal"]:
        prev_new = entry_hash(prev, e["direction"], h(e["tx_hash"]), e["recorded_at"])
        assert prev_new.hex() == e["entry_hash"]
        prev = prev_new
    for s in data["short_codes"]:
        assert short_code(uuid.UUID(s["id"])) == s["short_code"]


def test_payment(keys):
    data = load("payment.json")
    payer = keys["participants"][data["payer"]]
    key = crypto.private_key_from_int(int(payer["private_scalar"], 16))
    cert = Certificate.from_bytes(h(data["certificate"]))
    for case in data["cases"]:
        last = Transaction.from_bytes(h(case["last_tx"])) if case["last_tx"] else None
        kwargs = dict(payee_id=uuid.UUID(keys["participants"][case["payee"]]["id"]), amount=case["amount"],
                      now=case["now"], tx_id=uuid.UUID(case["tx_id"]))
        if "error" in case:
            with pytest.raises(PaymentError) as exc:
                create_payment(key, cert, last, **kwargs)
            assert exc.value.code == case["error"]
            continue
        tx = create_payment(key, cert, last, **kwargs)  # случайная подпись, как в Secure Enclave
        assert tx.body().hex() == case["expected"]["body"]
        assert crypto.verify(cert.public_key, tx.body(), h(case["expected"]["signature"]))
        assert create_payment(key, cert, last, deterministic=True, **kwargs).to_bytes().hex() == case["expected"]["raw"]


def test_receiver():
    data = load("receiver.json")
    for case in data["cases"]:
        journal = ReceiverJournal()
        for raw in case["journal"]:
            journal.record(Transaction.from_bytes(h(raw)))
        try:
            verify_incoming(case["qr"], node_public_key=h(data["node_public_key"]),
                            own_id=uuid.UUID(data["own_id"]), now=case["now"], journal=journal)
            got = {"result": "accept"}
        except Rejected as exc:
            got = {"result": "reject", "check": exc.check, "code": exc.code}
        assert got == case["expected"], case["name"]


def test_node(keys):
    data = load("node.json")
    certs = {}
    for p in keys["participants"].values():
        cert = Certificate.from_bytes(h(p["certificate"]["raw"]))
        certs[cert.serial] = cert
    for case in data["violations"]:
        txs = [Transaction.from_bytes(h(raw)) for raw in case["transactions"]]
        got = [
            {"kind": v.kind, "payer_id": str(v.payer_id), "seq": v.seq,
             "evidence": sorted(t.tx_hash.hex() for t in v.evidence)}
            for v in detect_violations(txs, certs)
        ]
        assert got == case["expected"], case["name"]
    for case in data["journal_chains"]:
        entries = [JournalEntry(index=e["index"], direction=e["direction"], tx=h(e["tx"]),
                                recorded_at=e["recorded_at"], entry_hash=h(e["entry_hash"]))
                   for e in case["entries"]]
        try:
            last = verify_journal_chain(entries, prev_entry_hash=h(case["prev_entry_hash"]),
                                        first_index=case["first_index"])
            got = {"result": "ok", "last_entry_hash": last.hex()}
        except JournalChainError as exc:
            got = {"result": "error", "index": exc.index}
        assert got == case["expected"], case["name"]
