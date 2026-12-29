import uuid

import pytest

from protocol import crypto
from protocol.formats import FormatError
from protocol.receipt import RECEIPT_SIZE, SyncReceipt, receipt_signature_valid, sign_receipt


def make(node_key, count=3):
    return sign_receipt(node_key, SyncReceipt(uuid.uuid4(), count, bytes(range(32)), 1_800_000_000))


def test_roundtrip_and_signature():
    node_key = crypto.generate_private_key()
    receipt = make(node_key)
    raw = receipt.to_bytes()
    assert len(raw) == RECEIPT_SIZE == 130
    parsed = SyncReceipt.from_bytes(raw)
    assert parsed == receipt
    assert parsed.accepted_up_to_index == 2
    assert receipt_signature_valid(parsed, crypto.public_key_bytes(node_key))


def test_empty_journal_receipt():
    receipt = SyncReceipt(uuid.uuid4(), 0, bytes(32), 1)
    assert receipt.accepted_up_to_index is None


def test_tampered_receipt_rejected():
    node_key = crypto.generate_private_key()
    raw = bytearray(make(node_key).to_bytes())
    raw[25] ^= 1  # байт в поле entry_count
    assert not receipt_signature_valid(SyncReceipt.from_bytes(bytes(raw)), crypto.public_key_bytes(node_key))


def test_other_key_rejected():
    receipt = make(crypto.generate_private_key())
    assert not receipt_signature_valid(receipt, crypto.public_key_bytes(crypto.generate_private_key()))


def test_wrong_kind_or_size():
    raw = bytearray(make(crypto.generate_private_key()).to_bytes())
    raw[1] = 0x00
    with pytest.raises(FormatError):
        SyncReceipt.from_bytes(bytes(raw))
    with pytest.raises(FormatError):
        SyncReceipt.from_bytes(bytes(raw[:-1]))
