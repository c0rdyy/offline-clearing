import uuid

import pytest

from protocol import crypto
from protocol.formats import (
    CERT_SIZE,
    QR_MAX_BYTES,
    QR_TX_SIZE,
    TX_SIZE,
    ZERO_HASH,
    Certificate,
    FormatError,
    PayeeCode,
    Transaction,
    TransactionCode,
    b64url_decode,
    b64url_encode,
    entry_hash,
    short_code,
)

PAYER = uuid.UUID("11111111-1111-4111-8111-111111111111")
PAYEE = uuid.UUID("22222222-2222-4222-8222-222222222222")


@pytest.fixture(scope="module")
def keys():
    return crypto.generate_private_key(), crypto.generate_private_key()


@pytest.fixture
def cert(keys):
    node, payer = keys
    c = Certificate(
        serial=7,
        participant_id=PAYER,
        public_key=crypto.public_key_bytes(payer),
        spend_cap=1_000_000,
        valid_from=1_765_000_000,
        valid_until=1_765_604_800,
    )
    return c.with_signature(crypto.sign(node, c.body()))


@pytest.fixture
def tx(keys):
    _, payer = keys
    t = Transaction(
        tx_id=uuid.UUID("33333333-3333-4333-8333-333333333333"),
        payer_id=PAYER,
        payee_id=PAYEE,
        amount=15_000,
        seq=1,
        cumulative=15_000,
        prev_hash=ZERO_HASH,
        created_at=1_765_100_000,
        cert_serial=7,
    )
    return t.with_signature(crypto.sign(payer, t.body()))


def test_sizes_match_protocol():
    assert CERT_SIZE == 174
    assert TX_SIZE == 177
    assert QR_TX_SIZE == 352


def test_certificate_roundtrip(cert):
    raw = cert.to_bytes()
    assert len(raw) == 174
    assert Certificate.from_bytes(raw) == cert
    assert Certificate.from_bytes(raw).to_bytes() == raw


def test_certificate_field_layout(cert):
    raw = cert.to_bytes()
    assert raw[0] == 1
    assert raw[1:5] == (7).to_bytes(4, "big")
    assert raw[5:21] == PAYER.bytes
    assert raw[21:86] == cert.public_key
    assert raw[86:94] == (1_000_000).to_bytes(8, "big")
    assert raw[94:102] == (1_765_000_000).to_bytes(8, "big")
    assert raw[102:110] == (1_765_604_800).to_bytes(8, "big")
    assert raw[110:] == cert.signature


def test_transaction_roundtrip(tx):
    raw = tx.to_bytes()
    assert len(raw) == 177
    assert Transaction.from_bytes(raw) == tx
    assert Transaction.from_bytes(raw).to_bytes() == raw


def test_transaction_field_layout(tx):
    raw = tx.to_bytes()
    assert raw[0] == 1
    assert raw[1:17] == tx.tx_id.bytes
    assert raw[17:33] == PAYER.bytes
    assert raw[33:49] == PAYEE.bytes
    assert raw[49:57] == (15_000).to_bytes(8, "big")
    assert raw[57:61] == (1).to_bytes(4, "big")
    assert raw[61:69] == (15_000).to_bytes(8, "big")
    assert raw[69:101] == ZERO_HASH
    assert raw[101:109] == (1_765_100_000).to_bytes(8, "big")
    assert raw[109:113] == (7).to_bytes(4, "big")
    assert raw[113:] == tx.signature


def test_tx_hash_covers_signature(tx):
    assert tx.tx_hash == crypto.sha256(tx.to_bytes())
    other = tx.with_signature(bytes(64))
    assert other.tx_hash != tx.tx_hash


@pytest.mark.parametrize("size", [0, 173, 175])
def test_certificate_wrong_length(cert, size):
    with pytest.raises(FormatError):
        Certificate.from_bytes((cert.to_bytes() * 2)[:size])


@pytest.mark.parametrize("size", [0, 176, 178])
def test_transaction_wrong_length(tx, size):
    with pytest.raises(FormatError):
        Transaction.from_bytes((tx.to_bytes() * 2)[:size])


def test_wrong_version_rejected(cert, tx):
    with pytest.raises(FormatError):
        Certificate.from_bytes(b"\x02" + cert.to_bytes()[1:])
    with pytest.raises(FormatError):
        Transaction.from_bytes(b"\x02" + tx.to_bytes()[1:])


def test_seq_zero_rejected(tx):
    """Номера платежей начинаются с 1: seq = 0 выпадал бы из проверок цепочки."""
    raw = bytearray(tx.to_bytes())
    raw[57:61] = (0).to_bytes(4, "big")
    with pytest.raises(FormatError):
        Transaction.from_bytes(bytes(raw))
    with pytest.raises(FormatError):
        Transaction(**{**tx.__dict__, "seq": 0}).body()


def test_amount_above_int64_rejected(tx):
    raw = bytearray(tx.to_bytes())
    raw[49:57] = (2**63).to_bytes(8, "big")
    with pytest.raises(FormatError):
        Transaction.from_bytes(bytes(raw))
    with pytest.raises(FormatError):
        Transaction(**{**tx.__dict__, "amount": -1}).body()


def test_transaction_qr_roundtrip_and_size(tx, cert):
    code = TransactionCode(tx, cert)
    raw = code.to_bytes()
    assert len(raw) == 352 and raw[0] == 0x02
    text = code.to_qr()
    assert len(text) == 470
    assert len(text.encode()) <= QR_MAX_BYTES
    assert "=" not in text and "+" not in text and "/" not in text
    assert TransactionCode.from_qr(text) == code


def test_transaction_qr_rejects_payee_code(tx, cert):
    raw = TransactionCode(tx, cert).to_bytes()
    with pytest.raises(FormatError):
        TransactionCode.from_bytes(b"\x01" + raw[1:])
    with pytest.raises(FormatError):
        TransactionCode.from_bytes(raw[:-1])


def test_payee_qr_roundtrip():
    code = PayeeCode(PAYEE, "Кофейня «Утро»")
    raw = code.to_bytes()
    assert raw[0] == 0x01 and len(raw) <= 49
    assert PayeeCode.from_qr(code.to_qr()) == code
    assert code.short_code == "2222"


def test_payee_name_limits():
    PayeeCode(PAYEE, "x" * 32).to_bytes()
    with pytest.raises(FormatError):
        PayeeCode(PAYEE, "x" * 33).to_bytes()
    with pytest.raises(FormatError):
        PayeeCode(PAYEE, "я" * 17).to_bytes()  # 34 байта UTF-8
    with pytest.raises(FormatError):
        PayeeCode(PAYEE, "").to_bytes()
    with pytest.raises(FormatError):
        PayeeCode.from_bytes(b"\x01" + PAYEE.bytes + b"\xff")


def test_short_code():
    assert short_code(uuid.UUID("abcdef01-0000-4000-8000-000000000000")) == "ABCD"


def test_b64url():
    data = bytes(range(256))
    assert b64url_decode(b64url_encode(data)) == data
    assert b64url_decode(b64url_encode(b"ab") + "==") == b"ab"
    with pytest.raises(FormatError):
        b64url_decode("abc+def/")
    with pytest.raises(FormatError):
        b64url_decode("")


def test_entry_hash_layout():
    tx_hash = bytes(range(32))
    h = entry_hash(ZERO_HASH, "out", tx_hash, 1_765_100_000)
    assert h == crypto.sha256(ZERO_HASH + b"\x01" + tx_hash + (1_765_100_000).to_bytes(8, "big"))
    assert entry_hash(ZERO_HASH, "in", tx_hash, 1_765_100_000) != h
    with pytest.raises(FormatError):
        entry_hash(ZERO_HASH, "sideways", tx_hash, 0)
