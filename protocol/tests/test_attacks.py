"""Пять атак из порядка приемки (docs/02_Протокол.md, раздел 7; T-4).

Каждый тест разыгрывает атаку целиком: оформление платежа, прием без сети
по п. 4.2 и, где это предусмотрено, проверку узла при синхронизации по п. 4.3.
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
    """Устройство получателя: журнал для проверок и прием платежа по QR-коду."""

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
    """Узел: проверить записи всех присланных журналов и найти нарушения."""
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


# 1 ------------------------------------------------------------------------
def test_attack1_double_spend_to_different_payees(world):
    """Плательщик с измененным приложением отдает один номер двум получателям."""
    a = world.participant("A", spend_cap=10_000)
    b, c = world.participant("B"), world.participant("C")
    dev_b, dev_c = Device(world, b), Device(world, c)

    t1 = a.pay(b, 10_000)
    a.sent.clear()  # откат состояния приложения: тот же seq и тот же лимит снова
    t1x = a.pay(c, 10_000)
    assert (t1.seq, t1x.seq) == (1, 1)

    # Без сети оба получателя не могут знать друг о друге и принимают платеж.
    dev_b.accept(qr(t1, a.cert))
    dev_c.accept(qr(t1x, a.cert))

    # При синхронизации любой из сторон узел выявляет нарушение.
    txs, violations, _ = node_sync(world, dev_b.entries, dev_c.entries)
    assert len(txs) == 2
    [v] = violations
    assert (v.kind, v.payer_id, v.seq) == (DOUBLE_SPEND, a.id, 1)
    assert {t.payee_id for t in v.evidence} == {b.id, c.id}
    assert all(crypto.verify(a.cert.public_key, t.body(), t.signature) for t in v.evidence)


def test_attack1_double_spend_by_skipping_seq(world):
    """Плательщик не повторяет номер, а пропускает его и не учитывает прошлый платеж в cumulative."""
    a = world.participant("A", spend_cap=10_000)
    b, c = world.participant("B"), world.participant("C")
    dev_b, dev_c = Device(world, b), Device(world, c)

    t1 = a.pay(b, 10_000)
    a.sent.clear()
    fresh = a.pay(c, 10_000)  # лимит снова полон
    t3 = Transaction(**{**fresh.__dict__, "seq": 3, "prev_hash": t1.tx_hash})
    t3 = t3.with_signature(crypto.sign(a.key, t3.body()))

    dev_b.accept(qr(t1, a.cert))
    # Получатель C видит плательщика впервые: cumulative = amount при seq 3 невозможно.
    with pytest.raises(Rejected) as exc:
        dev_c.accept(qr(t3, a.cert))
    assert exc.value.code == "chain_mismatch"

    # Хитрее: cumulative чуть больше amount. Без сети C это не отличит от честного
    # платежа, но при синхронизации обеих сторон узел видит, что через пропуск
    # накопленная сумма не выросла на 10 000 из t1.
    t3 = Transaction(**{**t3.__dict__, "amount": 9_998, "cumulative": 10_000})
    t3 = t3.with_signature(crypto.sign(a.key, t3.body()))
    dev_c.accept(qr(t3, a.cert))
    _, violations, _ = node_sync(world, dev_c.entries)
    assert violations == []  # t1 еще не пришел, пропуск сам по себе не нарушение
    _, violations, _ = node_sync(world, dev_b.entries, dev_c.entries)
    [v] = violations
    assert (v.kind, v.seq) == (CHAIN_BREAK, 3) and set(v.evidence) == {t1, t3}


# 2 ------------------------------------------------------------------------
@pytest.mark.parametrize("field,value", [("amount", 1_000_000), ("payee_id", "C")])
def test_attack2_change_amount_or_payee(world, field, value):
    """В подписанной транзакции меняют сумму или получателя."""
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

    # Узел тоже отклоняет запись, не обвиняя плательщика.
    with pytest.raises(Rejected) as exc:
        check_record(forged.to_bytes(), a.cert, world.node_pub)
    assert exc.value.code == "transaction_signature"


# 3 ------------------------------------------------------------------------
def test_attack3_delete_or_change_journal_entry(world):
    """Изменение или удаление записи журнала, чтобы скрыть платеж."""
    a, b = world.participant("A"), world.participant("B")
    txs = [a.pay(b, 100) for _ in range(4)]
    entries, prev = [], None
    for i, tx in enumerate(txs):
        prev = JournalEntry.append(prev, "out", tx.to_bytes(), T0 + i)
        entries.append(prev)
    verify_journal_chain(entries)

    # Удаление записи: цепочка entry_hash рвется.
    with pytest.raises(JournalChainError) as exc:
        verify_journal_chain(entries[:1] + entries[2:])
    assert exc.value.index == 2

    # Изменение записи: подмена транзакции во второй записи.
    other = a.pay(b, 5)
    tampered = entries.copy()
    tampered[1] = replace(entries[1], tx=other.to_bytes())
    with pytest.raises(JournalChainError) as exc:
        verify_journal_chain(tampered)
    assert exc.value.index == 1


def test_attack3_rewritten_journal_breaks_payment_chain(world):
    """Журнал переписан целиком с пересчетом entry_hash: выдает цепочка платежей."""
    a, b, c = world.participant("A"), world.participant("B"), world.participant("C")
    dev_b = Device(world, b)
    t1 = a.pay(c, 100)
    t2 = a.pay(b, 7_000)
    dev_b.accept(qr(t2, a.cert))

    # Плательщик удаляет t2 из журнала, пересчитывает entry_hash и платит дальше,
    # продолжая цепочку от t1, будто t2 не было; номер 3 берет, чтобы не совпасть с t2.
    a.sent = [t1]
    t3 = a.pay(c, 100)
    t3_forged = Transaction(**{**t3.__dict__, "seq": 3})
    t3_forged = t3_forged.with_signature(crypto.sign(a.key, t3_forged.body()))
    payer_journal, prev = [], None
    for i, tx in enumerate([t1, t3_forged]):
        prev = JournalEntry.append(prev, "out", tx.to_bytes(), T0 + i)
        payer_journal.append(prev)

    # Получатель B синхронизирует t2, и разрыв между seq 2 и 3 становится виден.
    _, violations, _ = node_sync(world, payer_journal, dev_b.entries)
    assert [(v.kind, v.seq) for v in violations] == [(CHAIN_BREAK, 3)]
    assert t2 in violations[0].evidence and t3_forged in violations[0].evidence


# 4 ------------------------------------------------------------------------
def test_attack4_replay_accepted_transaction(world):
    """Повторная передача ранее принятой транзакции."""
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

    # Если обе стороны прислали одну транзакцию, узел учитывает ее один раз.
    payer_journal = [JournalEntry.append(None, "out", t1.to_bytes(), T0)]
    txs, violations, _ = node_sync(world, payer_journal, dev_b.entries, dev_b.entries)
    assert txs == [t1] and violations == []


# 5 ------------------------------------------------------------------------
def test_attack5_expired_certificate(world):
    """Платеж по сертификату с истекшим сроком."""
    a, b = world.participant("A"), world.participant("B")
    dev_b = Device(world, b)
    expired_at = a.cert.valid_until + CLOCK_SKEW + 1

    # Честное приложение не оформит такой платеж; измененное подписывает в обход проверки
    # и ставит время внутри срока, но часы получателя показывают истечение.
    t1 = a.pay(b, 100)
    with pytest.raises(Rejected) as exc:
        dev_b.accept(qr(t1, a.cert), now=expired_at)
    assert exc.value.code == "certificate_expired"

    # С честным временем оформления платеж отклоняют и получатель, и узел.
    late = Transaction(**{**t1.__dict__, "created_at": expired_at, "tx_id": uuid.uuid4()})
    late = late.with_signature(crypto.sign(a.key, late.body()))
    with pytest.raises(Rejected) as exc:
        dev_b.accept(qr(late, a.cert), now=expired_at)
    assert exc.value.code == "certificate_expired"
    with pytest.raises(Rejected) as exc:
        check_record(late.to_bytes(), a.cert, world.node_pub)
    assert exc.value.code == "certificate_expired"
