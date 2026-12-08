import uuid

import pytest

from protocol import crypto
from protocol.certificates import DAY, certificate_signature_valid, compute_spend_cap, issue_certificate
from protocol.formats import ZERO_HASH
from protocol.payment import PaymentError, available_limit, create_payment

from .conftest import HOUR, T0


def test_compute_spend_cap():
    assert compute_spend_cap(0, 50_000) == 50_000
    assert compute_spend_cap(30_000, 20_000) == 50_000
    with pytest.raises(ValueError):
        compute_spend_cap(-1, 0)


def test_issue_certificate(world):
    key = crypto.generate_private_key()
    pid = uuid.uuid4()
    cert = world.issue(pid, crypto.public_key_bytes(key), 50_000)
    assert cert.valid_until - cert.valid_from == 7 * DAY
    assert certificate_signature_valid(cert, world.node_pub)
    other_node = crypto.generate_private_key()
    assert not certificate_signature_valid(cert, crypto.public_key_bytes(other_node))


def test_issue_certificate_rejects_bad_input(world):
    key = crypto.public_key_bytes(crypto.generate_private_key())
    with pytest.raises(ValueError):
        issue_certificate(world.node_key, serial=1, participant_id=uuid.uuid4(), public_key=key,
                          spend_cap=1, valid_from=T0, valid_until=T0)
    with pytest.raises(ValueError):
        issue_certificate(world.node_key, serial=1, participant_id=uuid.uuid4(), public_key=b"\x04" * 65,
                          spend_cap=1, valid_from=T0)


def test_first_payment(world):
    a, b = world.participant("A"), world.participant("B")
    tx = a.pay(b, 10_000)
    assert (tx.seq, tx.cumulative, tx.prev_hash) == (1, 10_000, ZERO_HASH)
    assert tx.payer_id == a.id and tx.payee_id == b.id
    assert tx.cert_serial == a.cert.serial
    assert crypto.verify(a.cert.public_key, tx.body(), tx.signature)


def test_chain_grows(world):
    a, b, c = world.participant("A"), world.participant("B"), world.participant("C")
    t1 = a.pay(b, 10_000)
    t2 = a.pay(c, 2_500)
    t3 = a.pay(b, 1)
    assert [t.seq for t in (t1, t2, t3)] == [1, 2, 3]
    assert [t.cumulative for t in (t1, t2, t3)] == [10_000, 12_500, 12_501]
    assert t2.prev_hash == t1.tx_hash and t3.prev_hash == t2.tx_hash
    assert available_limit(a.cert, a.last_tx) == 100_000 - 12_501


def test_chain_continues_under_new_certificate(world):
    a, b = world.participant("A", 20_000), world.participant("B")
    t1 = a.pay(b, 15_000)
    new_cert = world.issue(a.id, a.cert.public_key, 40_000, valid_from=T0 + DAY)
    t2 = a.pay(b, 20_000, now=T0 + DAY + HOUR, cert=new_cert)
    assert (t2.seq, t2.cumulative, t2.prev_hash, t2.cert_serial) == (2, 35_000, t1.tx_hash, new_cert.serial)


def test_limit_exceeded(world):
    a, b = world.participant("A", 10_000), world.participant("B")
    a.pay(b, 6_000)
    with pytest.raises(PaymentError) as exc:
        a.pay(b, 4_001)
    assert exc.value.code == "limit_exceeded"
    a.pay(b, 4_000)  # ровно до предела можно
    assert available_limit(a.cert, a.last_tx) == 0


def test_expired_certificate(world):
    a, b = world.participant("A"), world.participant("B")
    with pytest.raises(PaymentError) as exc:
        a.pay(b, 100, now=a.cert.valid_until + 1)
    assert exc.value.code == "certificate_expired"
    with pytest.raises(PaymentError) as exc:
        a.pay(b, 100, now=a.cert.valid_from - 1)
    assert exc.value.code == "certificate_not_yet_valid"


@pytest.mark.parametrize("amount", [0, -5])
def test_non_positive_amount(world, amount):
    a, b = world.participant("A"), world.participant("B")
    with pytest.raises(PaymentError) as exc:
        a.pay(b, amount)
    assert exc.value.code == "invalid_amount"


def test_wrong_key(world):
    a, b = world.participant("A"), world.participant("B")
    with pytest.raises(PaymentError) as exc:
        create_payment(b.key, a.cert, None, payee_id=b.id, amount=1, now=T0 + HOUR)
    assert exc.value.code == "wrong_key"
