"""Проверки получателя, п. 4.2 протокола: по тесту на каждую из 9 проверок."""

import uuid

import pytest

from protocol import crypto
from protocol.formats import Certificate, Transaction, TransactionCode
from protocol.verify import CLOCK_SKEW, ReceiverJournal, Rejected, verify_incoming

from .conftest import HOUR, T0

NOW = T0 + 2 * HOUR


@pytest.fixture
def setup(world):
    a, b = world.participant("A"), world.participant("B")
    return world, a, b, ReceiverJournal()


def receive(world, b, journal, payload, now=NOW):
    return verify_incoming(payload, node_public_key=world.node_pub, own_id=b.id, now=now, journal=journal)


def expect(check, code, fn, *args, **kwargs):
    with pytest.raises(Rejected) as exc:
        fn(*args, **kwargs)
    assert (exc.value.check, exc.value.code) == (check, code)
    assert exc.value.message  # причина для показа пользователю
    return exc.value


def resign(tx: Transaction, key, **changes) -> Transaction:
    t = Transaction(**{**tx.__dict__, **changes})
    return t.with_signature(crypto.sign(key, t.body()))


def test_valid_payment_accepted(setup):
    world, a, b, journal = setup
    tx = a.pay(b, 5_000)
    code = receive(world, b, journal, TransactionCode(tx, a.cert).to_qr())
    assert code.transaction == tx and code.certificate == a.cert
    journal.record(tx)
    tx2 = a.pay(b, 1_000)
    receive(world, b, journal, TransactionCode(tx2, a.cert).to_bytes())


def test_check1_format(setup):
    world, a, b, journal = setup
    raw = TransactionCode(a.pay(b, 100), a.cert).to_bytes()
    expect(1, "format", receive, world, b, journal, raw[:-1])
    expect(1, "format", receive, world, b, journal, b"\x02\x02" + raw[2:])  # версия транзакции 2
    expect(1, "format", receive, world, b, journal, "не base64!")


def test_check2_certificate_not_from_node(setup):
    world, a, b, journal = setup
    rogue = crypto.generate_private_key()
    fake = a.cert.with_signature(crypto.sign(rogue, a.cert.body()))
    tx = a.pay(b, 100, cert=fake)
    expect(2, "certificate_signature", receive, world, b, journal, TransactionCode(tx, fake))


def test_check2_raised_spend_cap(setup):
    world, a, b, journal = setup
    forged = Certificate(**{**a.cert.__dict__, "spend_cap": 10**9})
    tx = a.pay(b, 100, cert=forged)
    expect(2, "certificate_signature", receive, world, b, journal, TransactionCode(tx, forged))


def test_check3_certificate_of_other_participant(setup):
    world, a, b, journal = setup
    c = world.participant("C")
    tx = a.pay(b, 100)
    expect(3, "certificate_mismatch", receive, world, b, journal, TransactionCode(tx, c.cert))
    # Тот же участник, но другой номер сертификата.
    newer = world.issue(a.id, a.cert.public_key, a.cert.spend_cap)
    expect(3, "certificate_mismatch", receive, world, b, journal, TransactionCode(tx, newer))


def test_check4_expired_certificate(setup):
    world, a, b, journal = setup
    tx = a.pay(b, 100)
    late = a.cert.valid_until + CLOCK_SKEW + 1
    expect(4, "certificate_expired", receive, world, b, journal, TransactionCode(tx, a.cert), now=late)
    # В пределах допуска на расхождение часов платеж принимается.
    receive(world, b, journal, TransactionCode(tx, a.cert), now=a.cert.valid_until + CLOCK_SKEW)


def test_check4_created_at_outside_validity(setup):
    world, a, b, journal = setup
    tx = resign(a.pay(b, 100), a.key, created_at=a.cert.valid_until + CLOCK_SKEW + 1)
    expect(4, "certificate_expired", receive, world, b, journal, TransactionCode(tx, a.cert))
    tx = resign(tx, a.key, created_at=a.cert.valid_from - CLOCK_SKEW - 1)
    expect(4, "certificate_not_yet_valid", receive, world, b, journal, TransactionCode(tx, a.cert))


def test_check5_signature(setup):
    world, a, b, journal = setup
    tx = a.pay(b, 100)
    changed = Transaction(**{**tx.__dict__, "amount": 99})
    expect(5, "transaction_signature", receive, world, b, journal, TransactionCode(changed, a.cert))
    # Подписано чужим ключом.
    alien = resign(tx, crypto.generate_private_key())
    expect(5, "transaction_signature", receive, world, b, journal, TransactionCode(alien, a.cert))


def test_check6_wrong_payee(setup):
    world, a, b, journal = setup
    c = world.participant("C")
    tx = a.pay(c, 100)
    expect(6, "wrong_payee", receive, world, b, journal, TransactionCode(tx, a.cert))


def test_check7_amount_rules(setup):
    world, a, b, journal = setup
    tx = a.pay(b, 100)
    zero = resign(tx, a.key, amount=0, cumulative=0)
    expect(7, "invalid_amount", receive, world, b, journal, TransactionCode(zero, a.cert))
    above_cum = resign(tx, a.key, amount=200, cumulative=100)
    expect(7, "invalid_amount", receive, world, b, journal, TransactionCode(above_cum, a.cert))
    over_cap = resign(tx, a.key, amount=100, cumulative=a.cert.spend_cap + 1)
    expect(7, "limit_exceeded", receive, world, b, journal, TransactionCode(over_cap, a.cert))


def test_check8_duplicate_tx_id(setup):
    world, a, b, journal = setup
    tx = a.pay(b, 100)
    receive(world, b, journal, TransactionCode(tx, a.cert))
    journal.record(tx)
    expect(8, "duplicate", receive, world, b, journal, TransactionCode(tx, a.cert))


def test_check9_sequence_not_increasing(setup):
    world, a, b, journal = setup
    t1 = a.pay(b, 100)
    t2 = a.pay(b, 100)
    journal.record(t2)
    expect(9, "sequence", receive, world, b, journal, TransactionCode(t1, a.cert))
    # Новая транзакция с тем же номером, что уже принят (повторное расходование у того же получателя).
    same_seq = resign(t2, a.key, tx_id=uuid.uuid4())
    expect(9, "sequence", receive, world, b, journal, TransactionCode(same_seq, a.cert))


def test_check9_chain_mismatch(setup):
    world, a, b, journal = setup
    t1 = a.pay(b, 100)
    journal.record(t1)
    t2 = a.pay(b, 300)
    wrong_prev = resign(t2, a.key, prev_hash=bytes(32))
    expect(9, "chain_mismatch", receive, world, b, journal, TransactionCode(wrong_prev, a.cert))
    wrong_cum = resign(t2, a.key, cumulative=300)
    expect(9, "chain_mismatch", receive, world, b, journal, TransactionCode(wrong_cum, a.cert))
    receive(world, b, journal, TransactionCode(t2, a.cert))


def test_check9_gap_is_allowed(setup):
    world, a, b, journal = setup
    c = world.participant("C")
    t1 = a.pay(b, 100)
    journal.record(t1)
    a.pay(c, 100)  # seq 2 ушел другому получателю
    t3 = a.pay(b, 100)
    receive(world, b, journal, TransactionCode(t3, a.cert))


def test_check9_gap_requires_cumulative_growth(setup):
    """Через пропуск номера накопленная сумма должна вырасти хотя бы на amount + 1 за пропуск."""
    world, a, b, journal = setup
    t1 = a.pay(b, 5_000)
    journal.record(t1)
    # Плательщик пропускает seq 2 и не учитывает первый платеж в cumulative.
    t3 = resign(t1, a.key, tx_id=uuid.uuid4(), seq=3, prev_hash=t1.tx_hash, cumulative=5_000)
    expect(9, "chain_mismatch", receive, world, b, journal, TransactionCode(t3, a.cert))
    # Рост ровно на amount тоже мало: пропущенный seq 2 стоил хотя бы 1 копейку.
    t3 = resign(t3, a.key, cumulative=10_000)
    expect(9, "chain_mismatch", receive, world, b, journal, TransactionCode(t3, a.cert))
    receive(world, b, journal, TransactionCode(resign(t3, a.key, cumulative=10_001), a.cert))


def test_journal_record_keeps_highest_seq(setup):
    _, a, b, journal = setup
    t1, t2 = a.pay(b, 1), a.pay(b, 1)
    journal.record(t2)
    journal.record(t1)
    assert journal.last_by_payer[a.id] == t2
    assert journal.tx_ids == {t1.tx_id, t2.tx_id}
