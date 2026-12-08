"""Криптографические примитивы протокола (docs/02_Протокол.md, раздел 1).

- ECDSA на кривой P-256 с SHA-256.
- Подпись в формате r‖s (64 байта), как ее отдает CryptoKit.
- Открытый ключ: 65 байт, несжатая точка X9.63 (0x04 ‖ X ‖ Y).

Уточнение протокола: подпись приводится к форме с малым s (s ≤ n/2),
а проверка отклоняет подписи с большим s. Иначе по одной подписи (r, s)
любой может получить вторую верную подпись (r, n − s) того же текста,
и у одной транзакции окажется два разных tx_hash.
"""

from __future__ import annotations

import hashlib

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
from cryptography.hazmat.primitives.asymmetric.utils import (
    decode_dss_signature,
    encode_dss_signature,
)

CURVE = ec.SECP256R1()
# Порядок группы точек кривой P-256.
CURVE_ORDER = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
HALF_ORDER = CURVE_ORDER // 2

PUBLIC_KEY_SIZE = 65
SIGNATURE_SIZE = 64
HASH_SIZE = 32


class CryptoError(ValueError):
    """Неверный формат ключа или подписи."""


def sha256(data: bytes) -> bytes:
    return hashlib.sha256(data).digest()


# --- Ключи ---------------------------------------------------------------

def generate_private_key() -> ec.EllipticCurvePrivateKey:
    return ec.generate_private_key(CURVE)


def private_key_from_int(value: int) -> ec.EllipticCurvePrivateKey:
    """Детерминированный ключ из числа. Только для тестов и векторов."""
    return ec.derive_private_key(value, CURVE)


def private_key_to_int(key: ec.EllipticCurvePrivateKey) -> int:
    return key.private_numbers().private_value


def public_key_bytes(key: ec.EllipticCurvePrivateKey | ec.EllipticCurvePublicKey) -> bytes:
    """Открытый ключ в виде 65 байт X9.63."""
    if isinstance(key, ec.EllipticCurvePrivateKey):
        key = key.public_key()
    return key.public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)


def load_public_key(data: bytes) -> ec.EllipticCurvePublicKey:
    """Разбор 65 байт X9.63 с проверкой, что точка лежит на кривой."""
    if len(data) != PUBLIC_KEY_SIZE or data[0] != 0x04:
        raise CryptoError("открытый ключ должен быть несжатой точкой из 65 байт")
    try:
        return ec.EllipticCurvePublicKey.from_encoded_point(CURVE, data)
    except ValueError as exc:
        raise CryptoError("точка не лежит на кривой P-256") from exc


# --- Формат подписи ------------------------------------------------------

def raw_to_der(signature: bytes) -> bytes:
    """r‖s (64 байта) → DER."""
    r, s = split_raw(signature)
    return encode_dss_signature(r, s)


def der_to_raw(der: bytes) -> bytes:
    """DER → r‖s (64 байта)."""
    try:
        r, s = decode_dss_signature(der)
    except ValueError as exc:
        raise CryptoError("подпись DER повреждена") from exc
    if not (0 < r < CURVE_ORDER and 0 < s < CURVE_ORDER):
        raise CryptoError("r и s должны лежать в диапазоне 1..n−1")
    return r.to_bytes(32, "big") + s.to_bytes(32, "big")


def split_raw(signature: bytes) -> tuple[int, int]:
    if len(signature) != SIGNATURE_SIZE:
        raise CryptoError("подпись должна занимать 64 байта (r‖s)")
    return int.from_bytes(signature[:32], "big"), int.from_bytes(signature[32:], "big")


def is_low_s(signature: bytes) -> bool:
    _, s = split_raw(signature)
    return s <= HALF_ORDER


def normalize_low_s(signature: bytes) -> bytes:
    """Привести подпись r‖s к форме с s ≤ n/2 (для подписей из CryptoKit)."""
    r, s = split_raw(signature)
    if s > HALF_ORDER:
        s = CURVE_ORDER - s
    return r.to_bytes(32, "big") + s.to_bytes(32, "big")


# --- Подпись и проверка --------------------------------------------------

def sign(key: ec.EllipticCurvePrivateKey, message: bytes, *, deterministic: bool = False) -> bytes:
    """Подписать сообщение (хеш SHA-256 считается внутри) и вернуть r‖s с малым s.

    deterministic=True включает RFC 6979: одинаковый ключ и сообщение дают
    одинаковую подпись. Используется для воспроизводимых тестовых векторов.
    """
    algorithm = ec.ECDSA(hashes.SHA256(), deterministic_signing=deterministic)
    der = key.sign(message, algorithm)
    return normalize_low_s(der_to_raw(der))


def verify(public_key: bytes | ec.EllipticCurvePublicKey, message: bytes, signature: bytes) -> bool:
    """Проверить подпись r‖s. Подписи с большим s и неверного формата отклоняются."""
    try:
        if isinstance(public_key, (bytes, bytearray)):
            public_key = load_public_key(bytes(public_key))
        r, s = split_raw(signature)
    except CryptoError:
        return False
    if not (0 < r < CURVE_ORDER and 0 < s <= HALF_ORDER):
        return False
    try:
        public_key.verify(encode_dss_signature(r, s), message, ec.ECDSA(hashes.SHA256()))
    except InvalidSignature:
        return False
    return True
