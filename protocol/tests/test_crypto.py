import pytest

from protocol import crypto


@pytest.fixture(scope="module")
def key():
    return crypto.generate_private_key()


def test_sha256_known_value():
    assert crypto.sha256(b"abc").hex() == (
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    )


def test_public_key_is_65_bytes_x963(key):
    pub = crypto.public_key_bytes(key)
    assert len(pub) == 65 and pub[0] == 0x04
    assert crypto.public_key_bytes(crypto.load_public_key(pub)) == pub


def test_load_public_key_rejects_bad_points(key):
    pub = crypto.public_key_bytes(key)
    with pytest.raises(crypto.CryptoError):
        crypto.load_public_key(pub[:-1])
    with pytest.raises(crypto.CryptoError):
        crypto.load_public_key(b"\x02" + pub[1:])
    with pytest.raises(crypto.CryptoError):
        crypto.load_public_key(pub[:-1] + bytes([pub[-1] ^ 1]))  # точка вне кривой


def test_sign_and_verify(key):
    sig = crypto.sign(key, b"message")
    assert len(sig) == 64
    assert crypto.is_low_s(sig)
    assert crypto.verify(crypto.public_key_bytes(key), b"message", sig)


def test_verify_rejects_changed_data(key):
    sig = crypto.sign(key, b"message")
    assert not crypto.verify(crypto.public_key_bytes(key), b"messagE", sig)


def test_verify_rejects_other_key(key):
    sig = crypto.sign(key, b"message")
    other = crypto.generate_private_key()
    assert not crypto.verify(crypto.public_key_bytes(other), b"message", sig)


def test_verify_rejects_changed_signature(key):
    sig = bytearray(crypto.sign(key, b"message"))
    sig[10] ^= 0x01
    assert not crypto.verify(crypto.public_key_bytes(key), b"message", bytes(sig))


@pytest.mark.parametrize("bad", [b"", b"\x00" * 63, b"\x00" * 65, b"\x00" * 64, b"\xff" * 64])
def test_verify_rejects_malformed_signature(key, bad):
    assert not crypto.verify(crypto.public_key_bytes(key), b"message", bad)


def test_raw_der_roundtrip(key):
    sig = crypto.sign(key, b"message")
    der = crypto.raw_to_der(sig)
    assert der[0] == 0x30
    assert crypto.der_to_raw(der) == sig


def test_der_from_library_verifies_after_conversion(key):
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import ec

    der = key.sign(b"message", ec.ECDSA(hashes.SHA256()))
    raw = crypto.normalize_low_s(crypto.der_to_raw(der))
    assert crypto.verify(crypto.public_key_bytes(key), b"message", raw)


def test_der_rejects_garbage():
    with pytest.raises(crypto.CryptoError):
        crypto.der_to_raw(b"\x30\x00garbage")


def test_high_s_signature_rejected(key):
    sig = crypto.sign(key, b"message")
    r, s = crypto.split_raw(sig)
    high = r.to_bytes(32, "big") + (crypto.CURVE_ORDER - s).to_bytes(32, "big")
    assert not crypto.is_low_s(high)
    # Математически подпись верна, но протокол ее отклоняет (защита tx_hash от подмены).
    assert not crypto.verify(crypto.public_key_bytes(key), b"message", high)
    assert crypto.normalize_low_s(high) == sig


def test_deterministic_signing_is_reproducible():
    key = crypto.private_key_from_int(0x1234)
    a = crypto.sign(key, b"m", deterministic=True)
    b = crypto.sign(key, b"m", deterministic=True)
    assert a == b
    assert crypto.private_key_to_int(key) == 0x1234
