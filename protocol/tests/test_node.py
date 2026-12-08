"""Проверки узла при синхронизации, п. 4.3 протокола, и цепочка журнала."""

import uuid

import pytest

from protocol import crypto
from protocol.formats import ZERO_HASH, JournalEntry, Transaction
from protocol.verify import (
    CAP_EXCEEDED,
    CHAIN_BREAK,
    DOUBLE_SPEND,
    TX_ID_REUSE,
    JournalChainError,
    Rejected,
    check_record,
    deduplicate,
    detect_violations,
    verify_journal_chain,
)

from .conftest import T0


def resign(tx: Transaction, key, **changes) -> Transaction:
    t = Transaction(**{**tx.__dict__, **changes})
    return t.with_signature(crypto.sign(key, t.body()))


def kinds(violations):
    return sorted((v.kind, v.seq) for v in violations)


# --- check_record ----------------------------------------------------------

def test_check_record_accepts_valid(world):
    a, b = world.participant("A"), world.participant("B")
    tx = a.pay(b, 100)
    assert check_record(tx.to_bytes(), a.cert, world.node_pub) == tx


def test_check_record_rejects_bad_signature_without_blame(world):
    a, b = world.participant("A"), world.participant("B")
    raw = bytearray(a.pay(b, 100).to_bytes())
    raw[50] ^= 1  # сумма
    with pytest.raises(Rejected) as exc:
        check_record(bytes(raw), a.cert, world.node_pub)
    assert exc.value.code == "transaction_signature"


def test_check_record_rejects_foreign_certificate(world):
    a, b = world.participant("A"), world.participant("B")
    tx = a.pay(b, 100)
    with pytest.raises(Rejected) as exc:
        check_record(tx.to_bytes(), b.cert, world.node_pub)
    assert exc.value.code == "certificate_mismatch"
    rogue = crypto.generate_private_key()
    fake = a.cert.with_signature(crypto.sign(rogue, a.cert.body()))
    with pytest.raises(Rejected) as exc:
        check_record(tx.to_bytes(), fake, world.node_pub)
    assert exc.value.code == "certificate_signature"


def test_check_record_rejects_garbage(world):
    a = world.participant("A")
    with pytest.raises(Rejected) as exc:
        check_record(b"\x01" * 10, a.cert, world.node_pub)
    assert exc.value.code == "format"


# --- detect_violations -----------------------------------------------------

def test_honest_history_has_no_violations(world):
    a, b, c = world.participant("A"), world.participant("B"), world.participant("C")
    txs = [a.pay(b, 100), a.pay(c, 200), a.pay(b, 300), b.pay(c, 50)]
    assert detect_violations(txs, world.certs) == []


def test_duplicates_from_payer_and_payee_are_merged(world):
    a, b = world.participant("A"), world.participant("B")
    t1, t2 = a.pay(b, 100), a.pay(b, 200)
    from_payer, from_payee = [t1, t2], [Transaction.from_bytes(t1.to_bytes()), t2]
    assert deduplicate(from_payer + from_payee) == [t1, t2]
    assert detect_violations(from_payer + from_payee, world.certs) == []


def test_resigned_same_body_is_not_double_spend(world):
    a, b = world.participant("A"), world.participant("B")
    t1 = a.pay(b, 100)
    again = t1.with_signature(crypto.sign(a.key, t1.body()))  # ECDSA дает новую подпись
    assert again.tx_hash != t1.tx_hash
    assert deduplicate([t1, again]) == [t1]  # в клиринг идет один раз
    assert detect_violations([t1, again], world.certs) == []


def test_double_spend_detected_with_evidence(world):
    a, b, c = world.participant("A"), world.participant("B"), world.participant("C")
    t1 = a.pay(b, 100)
    a.sent.clear()  # приложение сброшено, номер 1 используется снова
    t1x = a.pay(c, 100)
    [v] = detect_violations([t1, t1x], world.certs)
    assert (v.kind, v.payer_id, v.seq) == (DOUBLE_SPEND, a.id, 1)
    assert set(v.evidence) == {t1, t1x}
    for tx in v.evidence:  # доказательство: обе транзакции подписаны ключом нарушителя
        assert crypto.verify(a.cert.public_key, tx.body(), tx.signature)


def test_chain_break_prev_hash(world):
    a, b = world.participant("A"), world.participant("B")
    t1 = a.pay(b, 100)
    t2 = resign(a.pay(b, 100), a.key, prev_hash=bytes(32))
    assert kinds(detect_violations([t1, t2], world.certs)) == [(CHAIN_BREAK, 2)]


def test_chain_break_cumulative(world):
    a, b = world.participant("A"), world.participant("B")
    t1 = a.pay(b, 500)
    t2 = resign(a.pay(b, 100), a.key, cumulative=100)  # «забыл» первый платеж
    [v] = detect_violations([t1, t2], world.certs)
    assert v.kind == CHAIN_BREAK and v.evidence == (t1, t2)


def test_chain_break_first_payment(world):
    a, b = world.participant("A"), world.participant("B")
    t1 = resign(a.pay(b, 100), a.key, prev_hash=b"\x01" * 32)
    assert kinds(detect_violations([t1], world.certs)) == [(CHAIN_BREAK, 1)]


def test_honest_gap_is_not_violation(world):
    a, b = world.participant("A"), world.participant("B")
    t1, _, t3 = a.pay(b, 1), a.pay(b, 1), a.pay(b, 1)
    assert detect_violations([t1, t3], world.certs) == []
    assert detect_violations([t3], world.certs) == []


def test_gap_without_cumulative_growth_is_chain_break(world):
    """Пропуск номера, чтобы не учитывать сделанные платежи: тратится больше предела."""
    a, b, c = world.participant("A", spend_cap=10_000), world.participant("B"), world.participant("C")
    t1 = a.pay(b, 10_000)
    t3 = resign(t1, a.key, tx_id=uuid.uuid4(), payee_id=c.id, seq=3, prev_hash=t1.tx_hash)
    [v] = detect_violations([t1, t3], world.certs)
    assert (v.kind, v.seq, v.evidence) == (CHAIN_BREAK, 3, (t1, t3))


def test_first_known_seq_with_too_small_cumulative(world):
    """Даже без ранних записей seq = 3 не может иметь cumulative = amount."""
    a, b = world.participant("A"), world.participant("B")
    t1 = a.pay(b, 100)
    t3 = resign(t1, a.key, tx_id=uuid.uuid4(), seq=3, prev_hash=t1.tx_hash)
    assert kinds(detect_violations([t3], world.certs)) == [(CHAIN_BREAK, 3)]
    assert detect_violations([resign(t3, a.key, cumulative=102)], world.certs) == []


def test_tx_id_reuse(world):
    """Один tx_id у двух разных платежей: обе записи сохраняются, нарушение фиксируется."""
    a, b, c = world.participant("A"), world.participant("B"), world.participant("C")
    t1, t2 = a.pay(b, 100), a.pay(c, 100)
    t2 = resign(t2, a.key, tx_id=t1.tx_id)
    assert deduplicate([t1, t2]) == [t1, t2]
    [v] = detect_violations([t1, t2], world.certs)
    assert (v.kind, v.seq, v.evidence) == (TX_ID_REUSE, 1, (t1, t2))


def test_missing_certificate_is_an_error(world):
    a, b = world.participant("A"), world.participant("B")
    with pytest.raises(ValueError):
        detect_violations([a.pay(b, 100)], {})


def test_cap_exceeded(world):
    a, b = world.participant("A", spend_cap=1_000), world.participant("B")
    t1 = a.pay(b, 900)
    t2 = resign(a.pay(b, 100), a.key, amount=600, cumulative=1_500)
    assert kinds(detect_violations([t1, t2], world.certs)) == [(CAP_EXCEEDED, 2)]


def test_double_spend_and_next_payment_continuing_one_branch(world):
    a, b, c = world.participant("A"), world.participant("B"), world.participant("C")
    t1 = a.pay(b, 100)
    t2 = a.pay(b, 100)
    a.sent.pop()
    t2x = a.pay(c, 100)
    t3 = a.pay(c, 100)  # продолжает t2x, разрыва нет
    assert kinds(detect_violations([t1, t2, t2x, t3], world.certs)) == [(DOUBLE_SPEND, 2)]


# --- Цепочка журнала -------------------------------------------------------

def build_journal(txs, start=T0):
    entries, prev = [], None
    for i, tx in enumerate(txs):
        prev = JournalEntry.append(prev, "out", tx.to_bytes(), start + i)
        entries.append(prev)
    return entries


def test_journal_chain_valid_and_resumable(world):
    a, b = world.participant("A"), world.participant("B")
    entries = build_journal([a.pay(b, 1) for _ in range(5)])
    assert entries[0].index == 0
    last = verify_journal_chain(entries)
    assert last == entries[-1].entry_hash
    # Продолжение после подтвержденной записи 2 (sync_state узла).
    assert verify_journal_chain(entries[3:], prev_entry_hash=entries[2].entry_hash, first_index=3) == last


def test_journal_chain_rejects_resume_from_wrong_point(world):
    a, b = world.participant("A"), world.participant("B")
    entries = build_journal([a.pay(b, 1) for _ in range(3)])
    with pytest.raises(JournalChainError):
        verify_journal_chain(entries[2:], prev_entry_hash=ZERO_HASH, first_index=2)
    with pytest.raises(JournalChainError):
        verify_journal_chain(entries[1:], prev_entry_hash=entries[0].entry_hash, first_index=2)
