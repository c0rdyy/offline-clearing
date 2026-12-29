"""Криптография протокола: ECDSA на кривой P-256 с SHA-256 (docs/02_Протокол.md, раздел 1).

Подпись хранится как пара чисел r‖s, всего 64 байта, открытый ключ как несжатая точка X9.63,
65 байт.

Протокол принимает только подписи с малым s, то есть s ≤ n/2. Иначе из подписи (r, s)
любой мог бы получить вторую верную подпись (r, n − s), и у одной транзакции появились бы
два разных хеша.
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
# Порядок группы точек P-256.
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
    """Создает новый закрытый ключ."""
    return ec.generate_private_key(CURVE)


def private_key_from_int(value: int) -> ec.EllipticCurvePrivateKey:
    """Создает закрытый ключ из числа. Только для тестов и векторов."""
    return ec.derive_private_key(value, CURVE)


def private_key_to_int(key: ec.EllipticCurvePrivateKey) -> int:
    return key.private_numbers().private_value


def public_key_bytes(key: ec.EllipticCurvePrivateKey | ec.EllipticCurvePublicKey) -> bytes:
    """Возвращает открытый ключ как несжатую точку X9.63."""
    if isinstance(key, ec.EllipticCurvePrivateKey):
        key = key.public_key()
    return key.public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)


def load_public_key(data: bytes) -> ec.EllipticCurvePublicKey:
    """Разбирает открытый ключ и проверяет, что точка лежит на кривой."""
    if len(data) != PUBLIC_KEY_SIZE or data[0] != 0x04:
        raise CryptoError("открытый ключ должен быть несжатой точкой из 65 байт")
    try:
        return ec.EllipticCurvePublicKey.from_encoded_point(CURVE, data)
    except ValueError as exc:
        raise CryptoError("точка не лежит на кривой P-256") from exc


# --- Формат подписи ------------------------------------------------------

def raw_to_der(signature: bytes) -> bytes:
    """Переводит подпись из r‖s в DER."""
    r, s = split_raw(signature)
    return encode_dss_signature(r, s)


def der_to_raw(der: bytes) -> bytes:
    """Переводит подпись из DER в r‖s."""
    try:
        r, s = decode_dss_signature(der)
    except ValueError as exc:
        raise CryptoError("подпись DER повреждена") from exc
    if not (0 < r < CURVE_ORDER and 0 < s < CURVE_ORDER):
        raise CryptoError("r и s должны лежать в диапазоне 1..n−1")
    return r.to_bytes(32, "big") + s.to_bytes(32, "big")


def split_raw(signature: bytes) -> tuple[int, int]:
    """Разделяет подпись r‖s на два числа."""
    if len(signature) != SIGNATURE_SIZE:
        raise CryptoError("подпись должна занимать 64 байта (r‖s)")
    return int.from_bytes(signature[:32], "big"), int.from_bytes(signature[32:], "big")


def is_low_s(signature: bytes) -> bool:
    """Проверяет, что в подписи малый s."""
    _, s = split_raw(signature)
    return s <= HALF_ORDER


def normalize_low_s(signature: bytes) -> bytes:
    """Приводит подпись к форме с малым s."""
    r, s = split_raw(signature)
    if s > HALF_ORDER:
        s = CURVE_ORDER - s
    return r.to_bytes(32, "big") + s.to_bytes(32, "big")


# --- Подпись и проверка --------------------------------------------------

def sign(key: ec.EllipticCurvePrivateKey, message: bytes, *, deterministic: bool = False) -> bytes:
    """Подписывает сообщение и возвращает r‖s с малым s. SHA-256 вычисляется внутри.

    Если включен deterministic, подпись вычисляется по RFC 6979 и для одних и тех же данных
    всегда одинакова. Это нужно для тестовых векторов.
    """
    algorithm = ec.ECDSA(hashes.SHA256(), deterministic_signing=deterministic)
    der = key.sign(message, algorithm)
    return normalize_low_s(der_to_raw(der))


def verify(public_key: bytes | ec.EllipticCurvePublicKey, message: bytes, signature: bytes) -> bool:
    """Проверяет подпись r‖s. Подпись с большим s считается неверной."""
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
