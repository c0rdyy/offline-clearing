"""Пять атак из docs/02_Протокол.md, раздел 7.

Каждый тест разыгрывает атаку целиком: создание платежа, прием без сети и, если нужно,
проверку узлом при синхронизации.
"""

import uuid
from dataclasses import replace

import pytest

from protocol import crypto
from protocol.formats import JournalEntry, Transaction, TransactionCode
from protocol.verify import (
    CHAIN_BREAK,
    CLOCK_SKEW,
    DOUBLE_SPEND,
    JournalChainError,
    ReceiverJournal,
    Rejected,
    check_record,
    deduplicate,
    detect_violations,
    verify_incoming,
    verify_journal_chain,
)

from .conftest import HOUR, T0

NOW = T0 + 2 * HOUR


class Device:
    """Устройство получателя с журналом."""

    def __init__(self, world, participant):
        self.world = world
        self.p = participant
        self.journal = ReceiverJournal()
        self.entries: list[JournalEntry] = []

    def accept(self, qr: str, now: int = NOW) -> Transaction:
        code = verify_incoming(qr, node_public_key=self.world.node_pub, own_id=self.p.id, now=now, journal=self.journal)
        prev = self.entries[-1] if self.entries else None
        self.entries.append(
            JournalEntry.append(prev, "in", code.transaction.to_bytes(), now, code.certificate.to_bytes())
        )
        self.journal.record(code.transaction)
        return code.transaction


def node_sync(world, *journals):
    """Проверяет записи всех присланных журналов и ищет нарушения, как это делает узел."""
    accepted, rejected = [], []
    for entries in journals:
        verify_journal_chain(entries)
        for e in entries:
            tx = Transaction.from_bytes(e.tx)
            try:
                accepted.append(check_record(e.tx, world.certs[tx.cert_serial], world.node_pub))
            except Rejected as exc:
                rejected.append(exc)
    txs = deduplicate(accepted)
    return txs, detect_violations(txs, world.certs), rejected


def qr(tx, cert):
    return TransactionCode(tx, cert).to_qr()


# --- 1. Повторное расходование -------------------------------------------
def test_attack1_double_spend_to_different_payees(world):
    """Нарушитель отдает платежи с одним номером двум получателям."""
    a = world.participant("A", spend_cap=10_000)
    b, c = world.participant("B"), world.participant("C")
    dev_b, dev_c = Device(world, b), Device(world, c)

    t1 = a.pay(b, 10_000)
    a.sent.clear()  # нарушитель вернул приложение в прежнее состояние
    t1x = a.pay(c, 10_000)
    assert (t1.seq, t1x.seq) == (1, 1)

    # Без сети получатели не знают друг о друге, и оба принимают платеж.
    dev_b.accept(qr(t1, a.cert))
    dev_c.accept(qr(t1x, a.cert))

    # Нарушение обнаруживается, когда синхронизируются обе стороны.
    txs, violations, _ = node_sync(world, dev_b.entries, dev_c.entries)
    assert len(txs) == 2
    [v] = violations
    assert (v.kind, v.payer_id, v.seq) == (DOUBLE_SPEND, a.id, 1)
    assert {t.payee_id for t in v.evidence} == {b.id, c.id}
    assert all(crypto.verify(a.cert.public_key, t.body(), t.signature) for t in v.evidence)


def test_attack1_double_spend_by_skipping_seq(world):
    """Нарушитель пропускает номер и не учитывает прошлый платеж в накопленной сумме."""
    a = world.participant("A", spend_cap=10_000)
    b, c = world.participant("B"), world.participant("C")
    dev_b, dev_c = Device(world, b), Device(world, c)

    t1 = a.pay(b, 10_000)
    a.sent.clear()
    fresh = a.pay(c, 10_000)  # остаток снова полный
    t3 = Transaction(**{**fresh.__dict__, "seq": 3, "prev_hash": t1.tx_hash})
    t3 = t3.with_signature(crypto.sign(a.key, t3.body()))

    dev_b.accept(qr(t1, a.cert))
    # C видит плательщика впервые, но накопленная сумма при номере 3 слишком мала.
    with pytest.raises(Rejected) as exc:
        dev_c.accept(qr(t3, a.cert))
    assert exc.value.code == "chain_mismatch"

    # Накопленная сумма чуть больше суммы платежа. Без сети такой платеж не отличить
    # от честного, но после синхронизации узел видит, что за пропущенный номер
    # она выросла слишком мало.
    t3 = Transaction(**{**t3.__dict__, "amount": 9_998, "cumulative": 10_000})
    t3 = t3.with_signature(crypto.sign(a.key, t3.body()))
    dev_c.accept(qr(t3, a.cert))
    _, violations, _ = node_sync(world, dev_c.entries)
    assert violations == []  # t1 еще не пришел, а пропуск номера сам по себе не нарушение
    _, violations, _ = node_sync(world, dev_b.entries, dev_c.entries)
    [v] = violations
    assert (v.kind, v.seq) == (CHAIN_BREAK, 3) and set(v.evidence) == {t1, t3}


# --- 2. Изменение суммы или получателя -----------------------------------
@pytest.mark.parametrize("field,value", [("amount", 1_000_000), ("payee_id", "C")])
def test_attack2_change_amount_or_payee(world, field, value):
    """Подписанную транзакцию изменяют после подписи."""
    a = world.participant("A", spend_cap=10_000_000)
    b, c = world.participant("B"), world.participant("C")
    t1 = a.pay(b, 1_000)
    if field == "payee_id":
        value = c.id
    forged = replace(t1, **{field: value, "cumulative": max(t1.cumulative, value) if field == "amount" else t1.cumulative})

    receiver = Device(world, c if field == "payee_id" else b)
    with pytest.raises(Rejected) as exc:
        receiver.accept(qr(forged, a.cert))
    assert exc.value.code == "transaction_signature"

    # Узел тоже отклоняет запись, но нарушением плательщика это не считает.
    with pytest.raises(Rejected) as exc:
        check_record(forged.to_bytes(), a.cert, world.node_pub)
    assert exc.value.code == "transaction_signature"


# --- 3. Изменение журнала ------------------------------------------------
def test_attack3_delete_or_change_journal_entry(world):
    """Запись журнала изменяют или удаляют, чтобы скрыть платеж."""
    a, b = world.participant("A"), world.participant("B")
    txs = [a.pay(b, 100) for _ in range(4)]
    entries, prev = [], None
    for i, tx in enumerate(txs):
        prev = JournalEntry.append(prev, "out", tx.to_bytes(), T0 + i)
        entries.append(prev)
    verify_journal_chain(entries)

    # Запись удалена, цепочка хешей разорвана.
    with pytest.raises(JournalChainError) as exc:
        verify_journal_chain(entries[:1] + entries[2:])
    assert exc.value.index == 2

    # Во второй записи подменена транзакция.
    other = a.pay(b, 5)
    tampered = entries.copy()
    tampered[1] = replace(entries[1], tx=other.to_bytes())
    with pytest.raises(JournalChainError) as exc:
        verify_journal_chain(tampered)
    assert exc.value.index == 1


def test_attack3_rewritten_journal_breaks_payment_chain(world):
    """Журнал переписан вместе с хешами, но нарушение видно по цепочке платежей."""
    a, b, c = world.participant("A"), world.participant("B"), world.participant("C")
    dev_b = Device(world, b)
    t1 = a.pay(c, 100)
    t2 = a.pay(b, 7_000)
    dev_b.accept(qr(t2, a.cert))

    # Плательщик удаляет t2 и продолжает цепочку от t1. Номер 3 он берет, чтобы
    # не совпасть с номером удаленного платежа.
    a.sent = [t1]
    t3 = a.pay(c, 100)
    t3_forged = Transaction(**{**t3.__dict__, "seq": 3})
    t3_forged = t3_forged.with_signature(crypto.sign(a.key, t3_forged.body()))
    payer_journal, prev = [], None
    for i, tx in enumerate([t1, t3_forged]):
        prev = JournalEntry.append(prev, "out", tx.to_bytes(), T0 + i)
        payer_journal.append(prev)

    # После синхронизации B узел узнает о t2 и видит разрыв между номерами 2 и 3.
    _, violations, _ = node_sync(world, payer_journal, dev_b.entries)
    assert [(v.kind, v.seq) for v in violations] == [(CHAIN_BREAK, 3)]
    assert t2 in violations[0].evidence and t3_forged in violations[0].evidence


# --- 4. Повторная передача -----------------------------------------------
def test_attack4_replay_accepted_transaction(world):
    """Уже принятую транзакцию передают еще раз."""
    a, b, c = world.participant("A"), world.participant("B"), world.participant("C")
    dev_b, dev_c = Device(world, b), Device(world, c)
    t1 = a.pay(b, 500)
    dev_b.accept(qr(t1, a.cert))

    with pytest.raises(Rejected) as exc:  # тому же получателю
        dev_b.accept(qr(t1, a.cert))
    assert exc.value.code == "duplicate"

    with pytest.raises(Rejected) as exc:  # другому получателю
        dev_c.accept(qr(t1, a.cert))
    assert exc.value.code == "wrong_payee"

    # Транзакцию прислали обе стороны, но узел учитывает ее один раз.
    payer_journal = [JournalEntry.append(None, "out", t1.to_bytes(), T0)]
    txs, violations, _ = node_sync(world, payer_journal, dev_b.entries, dev_b.entries)
    assert txs == [t1] and violations == []


# --- 5. Истекший сертификат ----------------------------------------------
def test_attack5_expired_certificate(world):
    """Платеж под сертификатом, срок которого истек."""
    a, b = world.participant("A"), world.participant("B")
    dev_b = Device(world, b)
    expired_at = a.cert.valid_until + CLOCK_SKEW + 1

    # Измененное приложение подписывает платеж в обход проверки и ставит время внутри
    # срока сертификата, но по часам получателя срок уже истек.
    t1 = a.pay(b, 100)
    with pytest.raises(Rejected) as exc:
        dev_b.accept(qr(t1, a.cert), now=expired_at)
    assert exc.value.code == "certificate_expired"

    # Если время указано честно, платеж отклоняют и получатель, и узел.
    late = Transaction(**{**t1.__dict__, "created_at": expired_at, "tx_id": uuid.uuid4()})
    late = late.with_signature(crypto.sign(a.key, late.body()))
    with pytest.raises(Rejected) as exc:
        dev_b.accept(qr(late, a.cert), now=expired_at)
    assert exc.value.code == "certificate_expired"
    with pytest.raises(Rejected) as exc:
        check_record(late.to_bytes(), a.cert, world.node_pub)
    assert exc.value.code == "certificate_expired"
