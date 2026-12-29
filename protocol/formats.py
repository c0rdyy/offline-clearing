"""Двоичные форматы протокола (docs/02_Протокол.md, разделы 2 и 5).

Числа записываются без знака старшим байтом вперед, суммы хранятся в копейках, время
в секундах Unix. Суммы и время не превышают 2^63 − 1, чтобы помещаться в Int64 на клиенте
и в bigint в базе узла.
"""

from __future__ import annotations

import base64
import struct
import uuid
from dataclasses import dataclass, field, replace

from . import PROTOCOL_VERSION
from .crypto import HASH_SIZE, PUBLIC_KEY_SIZE, SIGNATURE_SIZE, sha256

MAX_INT64 = 2**63 - 1
ZERO_HASH = bytes(HASH_SIZE)


class FormatError(ValueError):
    """Двоичная запись не соответствует формату протокола."""


# --- Сертификат ----------------------------------------------------------

# version, serial, participant_id, public_key, spend_cap, valid_from, valid_until
_CERT_BODY = struct.Struct(">B I 16s 65s Q Q Q")
CERT_BODY_SIZE = _CERT_BODY.size  # 110
CERT_SIZE = CERT_BODY_SIZE + SIGNATURE_SIZE  # 174


@dataclass(frozen=True)
class Certificate:
    """Сертификат участника: узел подтверждает его ключ и предел трат на срок действия."""

    serial: int
    participant_id: uuid.UUID
    public_key: bytes
    spend_cap: int
    valid_from: int
    valid_until: int
    signature: bytes = field(default=bytes(SIGNATURE_SIZE), repr=False)
    version: int = PROTOCOL_VERSION

    def body(self) -> bytes:
        """Возвращает поля, которые подписывает узел."""
        _check_u32(self.serial, "serial")
        _check_int64(self.spend_cap, "spend_cap")
        _check_int64(self.valid_from, "valid_from")
        _check_int64(self.valid_until, "valid_until")
        if len(self.public_key) != PUBLIC_KEY_SIZE:
            raise FormatError("public_key должен занимать 65 байт")
        return _CERT_BODY.pack(
            self.version,
            self.serial,
            self.participant_id.bytes,
            self.public_key,
            self.spend_cap,
            self.valid_from,
            self.valid_until,
        )

    def to_bytes(self) -> bytes:
        if len(self.signature) != SIGNATURE_SIZE:
            raise FormatError("подпись должна занимать 64 байта")
        return self.body() + self.signature

    @classmethod
    def from_bytes(cls, data: bytes) -> "Certificate":
        if len(data) != CERT_SIZE:
            raise FormatError(f"сертификат должен занимать {CERT_SIZE} байта, получено {len(data)}")
        version, serial, pid, pub, cap, vf, vu = _CERT_BODY.unpack_from(data)
        if version != PROTOCOL_VERSION:
            raise FormatError(f"неподдерживаемая версия сертификата {version}")
        for name, value in (("spend_cap", cap), ("valid_from", vf), ("valid_until", vu)):
            _check_int64(value, name)
        return cls(
            serial=serial,
            participant_id=uuid.UUID(bytes=pid),
            public_key=pub,
            spend_cap=cap,
            valid_from=vf,
            valid_until=vu,
            signature=bytes(data[CERT_BODY_SIZE:]),
            version=version,
        )

    def with_signature(self, signature: bytes) -> "Certificate":
        return replace(self, signature=signature)


# --- Транзакция ----------------------------------------------------------

# version, tx_id, payer_id, payee_id, amount, seq, cumulative, prev_hash, created_at, cert_serial
_TX_BODY = struct.Struct(">B 16s 16s 16s Q I Q 32s Q I")
TX_BODY_SIZE = _TX_BODY.size  # 113
TX_SIZE = TX_BODY_SIZE + SIGNATURE_SIZE  # 177


@dataclass(frozen=True)
class Transaction:
    """Платеж, подписанный плательщиком.

    Платежи одного плательщика образуют цепочку: seq растет на единицу, cumulative накапливает
    сумму всех платежей, prev_hash хранит хеш предыдущей транзакции.
    """

    tx_id: uuid.UUID
    payer_id: uuid.UUID
    payee_id: uuid.UUID
    amount: int
    seq: int
    cumulative: int
    prev_hash: bytes
    created_at: int
    cert_serial: int
    signature: bytes = field(default=bytes(SIGNATURE_SIZE), repr=False)
    version: int = PROTOCOL_VERSION

    def body(self) -> bytes:
        """Возвращает поля, которые подписывает плательщик."""
        _check_int64(self.amount, "amount")
        _check_int64(self.cumulative, "cumulative")
        _check_int64(self.created_at, "created_at")
        _check_u32(self.seq, "seq")
        if self.seq < 1:
            raise FormatError("seq начинается с 1")
        _check_u32(self.cert_serial, "cert_serial")
        if len(self.prev_hash) != HASH_SIZE:
            raise FormatError("prev_hash должен занимать 32 байта")
        return _TX_BODY.pack(
            self.version,
            self.tx_id.bytes,
            self.payer_id.bytes,
            self.payee_id.bytes,
            self.amount,
            self.seq,
            self.cumulative,
            self.prev_hash,
            self.created_at,
            self.cert_serial,
        )

    def to_bytes(self) -> bytes:
        if len(self.signature) != SIGNATURE_SIZE:
            raise FormatError("подпись должна занимать 64 байта")
        return self.body() + self.signature

    @property
    def tx_hash(self) -> bytes:
        """SHA-256 всей транзакции вместе с подписью."""
        return sha256(self.to_bytes())

    @classmethod
    def from_bytes(cls, data: bytes) -> "Transaction":
        if len(data) != TX_SIZE:
            raise FormatError(f"транзакция должна занимать {TX_SIZE} байт, получено {len(data)}")
        (version, tx_id, payer, payee, amount, seq, cum, prev, created, serial) = _TX_BODY.unpack_from(data)
        if version != PROTOCOL_VERSION:
            raise FormatError(f"неподдерживаемая версия транзакции {version}")
        for name, value in (("amount", amount), ("cumulative", cum), ("created_at", created)):
            _check_int64(value, name)
        if seq < 1:
            raise FormatError("seq начинается с 1")
        return cls(
            tx_id=uuid.UUID(bytes=tx_id),
            payer_id=uuid.UUID(bytes=payer),
            payee_id=uuid.UUID(bytes=payee),
            amount=amount,
            seq=seq,
            cumulative=cum,
            prev_hash=prev,
            created_at=created,
            cert_serial=serial,
            signature=bytes(data[TX_BODY_SIZE:]),
            version=version,
        )

    def with_signature(self, signature: bytes) -> "Transaction":
        return replace(self, signature=signature)


# --- QR-коды -------------------------------------------------------------

QR_TYPE_PAYEE = 0x01
QR_TYPE_TRANSACTION = 0x02
PAYEE_NAME_MAX = 32
QR_TX_SIZE = 1 + TX_SIZE + CERT_SIZE  # 352
QR_MAX_BYTES = 1024  # наибольший размер содержимого QR-кода


def b64url_encode(data: bytes) -> str:
    """Кодирует данные в Base64URL без символов '='."""
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def b64url_decode(text: str) -> bytes:
    """Декодирует Base64URL. Символы '=' в конце необязательны."""
    text = text.strip()
    if not text or any(c not in _B64URL_ALPHABET for c in text.rstrip("=")):
        raise FormatError("строка не является Base64URL")
    try:
        return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
    except ValueError as exc:
        raise FormatError("строка не является Base64URL") from exc


_B64URL_ALPHABET = frozenset("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")


@dataclass(frozen=True)
class PayeeCode:
    """Содержимое QR-кода получателя: вид кода, идентификатор и имя в UTF-8."""

    payee_id: uuid.UUID
    name: str

    def to_bytes(self) -> bytes:
        name = self.name.encode("utf-8")
        if not name or len(name) > PAYEE_NAME_MAX:
            raise FormatError(f"имя получателя должно занимать от 1 до {PAYEE_NAME_MAX} байт UTF-8")
        return bytes([QR_TYPE_PAYEE]) + self.payee_id.bytes + name

    @classmethod
    def from_bytes(cls, data: bytes) -> "PayeeCode":
        if len(data) < 18 or len(data) > 17 + PAYEE_NAME_MAX:
            raise FormatError("неверная длина кода получателя")
        if data[0] != QR_TYPE_PAYEE:
            raise FormatError("это не код получателя")
        try:
            name = data[17:].decode("utf-8")
        except UnicodeDecodeError as exc:
            raise FormatError("имя получателя не в UTF-8") from exc
        return cls(payee_id=uuid.UUID(bytes=bytes(data[1:17])), name=name)

    def to_qr(self) -> str:
        return b64url_encode(self.to_bytes())

    @classmethod
    def from_qr(cls, text: str) -> "PayeeCode":
        return cls.from_bytes(b64url_decode(text))

    @property
    def short_code(self) -> str:
        """Короткий код для сверки вслух."""
        return short_code(self.payee_id)


def short_code(participant_id: uuid.UUID) -> str:
    """Возвращает первые 4 шестнадцатеричных символа идентификатора."""
    return participant_id.bytes.hex()[:4].upper()


@dataclass(frozen=True)
class TransactionCode:
    """Содержимое QR-кода платежа: вид кода, транзакция и сертификат плательщика."""

    transaction: Transaction
    certificate: Certificate

    def to_bytes(self) -> bytes:
        return bytes([QR_TYPE_TRANSACTION]) + self.transaction.to_bytes() + self.certificate.to_bytes()

    @classmethod
    def from_bytes(cls, data: bytes) -> "TransactionCode":
        if len(data) != QR_TX_SIZE:
            raise FormatError(f"код транзакции должен занимать {QR_TX_SIZE} байта")
        if data[0] != QR_TYPE_TRANSACTION:
            raise FormatError("это не код транзакции")
        return cls(
            transaction=Transaction.from_bytes(data[1 : 1 + TX_SIZE]),
            certificate=Certificate.from_bytes(data[1 + TX_SIZE :]),
        )

    def to_qr(self) -> str:
        return b64url_encode(self.to_bytes())

    @classmethod
    def from_qr(cls, text: str) -> "TransactionCode":
        return cls.from_bytes(b64url_decode(text))


# --- Запись журнала ------------------------------------------------------

DIRECTION_OUT = 0x01  # отправленный платеж
DIRECTION_IN = 0x02  # полученный платеж
_DIRECTIONS = {"out": DIRECTION_OUT, "in": DIRECTION_IN}


def entry_hash(prev_entry_hash: bytes, direction: str, tx_hash: bytes, recorded_at: int) -> bytes:
    """Вычисляет хеш записи журнала, который связывает ее с предыдущей.

    Формула: SHA-256(prev_entry_hash ‖ направление ‖ tx_hash ‖ время записи). Направление
    занимает 1 байт, время 8 байт. Для первой записи prev_entry_hash равен ZERO_HASH.
    """
    if direction not in _DIRECTIONS:
        raise FormatError("направление должно быть 'out' или 'in'")
    if len(prev_entry_hash) != HASH_SIZE or len(tx_hash) != HASH_SIZE:
        raise FormatError("хеши должны занимать 32 байта")
    _check_int64(recorded_at, "recorded_at")
    return sha256(prev_entry_hash + bytes([_DIRECTIONS[direction]]) + tx_hash + recorded_at.to_bytes(8, "big"))


@dataclass(frozen=True)
class JournalEntry:
    """Запись локального журнала."""

    index: int
    direction: str  # "out" или "in"
    tx: bytes  # транзакция в двоичном виде
    recorded_at: int
    entry_hash: bytes
    payer_certificate: bytes | None = None  # только у входящих платежей

    @property
    def tx_hash(self) -> bytes:
        return sha256(self.tx)

    @classmethod
    def append(
        cls,
        prev: "JournalEntry | None",
        direction: str,
        tx: bytes,
        recorded_at: int,
        payer_certificate: bytes | None = None,
    ) -> "JournalEntry":
        """Создает запись, которая продолжает журнал после prev, или первую, если prev не задан."""
        index = prev.index + 1 if prev else 0
        prev_hash = prev.entry_hash if prev else ZERO_HASH
        return cls(
            index=index,
            direction=direction,
            tx=tx,
            recorded_at=recorded_at,
            entry_hash=entry_hash(prev_hash, direction, sha256(tx), recorded_at),
            payer_certificate=payer_certificate,
        )


# --- Проверка значений ---------------------------------------------------

def _check_int64(value: int, name: str) -> None:
    if not isinstance(value, int) or value < 0 or value > MAX_INT64:
        raise FormatError(f"{name} должно быть целым от 0 до 2^63 − 1")


def _check_u32(value: int, name: str) -> None:
    if not isinstance(value, int) or value < 0 or value > 0xFFFFFFFF:
        raise FormatError(f"{name} должно быть целым от 0 до 2^32 − 1")
