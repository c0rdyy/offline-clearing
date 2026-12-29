"""Квитанция узла о приеме журнала.

Узел подписывает квитанцию своим ключом. Клиент хранит ее как доказательство того, что узел
принял записи до указанного номера.

Двоичный формат, 130 байт, числа старшим байтом вперед:

| Поле | Байт | Содержание |
|---|---|---|
| version | 1 | Версия формата |
| kind | 1 | Вид записи 0x52, чтобы подпись нельзя было выдать за подпись другой записи |
| participant_id | 16 | Участник, приславший журнал |
| entry_count | 8 | Сколько записей журнала принято |
| last_entry_hash | 32 | Хеш последней принятой записи, нули при пустом журнале |
| issued_at | 8 | Время выдачи |
| signature | 64 | Подпись узла r‖s над предыдущими полями |
"""

from __future__ import annotations

import struct
import uuid
from dataclasses import dataclass, field, replace

from cryptography.hazmat.primitives.asymmetric import ec

from . import PROTOCOL_VERSION, crypto
from .formats import MAX_INT64, FormatError

RECEIPT_KIND = 0x52
_BODY = struct.Struct(">B B 16s Q 32s Q")
RECEIPT_BODY_SIZE = _BODY.size  # 66
RECEIPT_SIZE = RECEIPT_BODY_SIZE + crypto.SIGNATURE_SIZE  # 130


@dataclass(frozen=True)
class SyncReceipt:
    """Квитанция узла о приеме журнала."""

    participant_id: uuid.UUID
    entry_count: int
    last_entry_hash: bytes
    issued_at: int
    signature: bytes = field(default=bytes(crypto.SIGNATURE_SIZE), repr=False)
    version: int = PROTOCOL_VERSION

    @property
    def accepted_up_to_index(self) -> int | None:
        """Номер последней принятой записи или None, если узел еще ничего не принял."""
        return self.entry_count - 1 if self.entry_count else None

    def body(self) -> bytes:
        """Возвращает поля, которые подписывает узел."""
        for name, value in (("entry_count", self.entry_count), ("issued_at", self.issued_at)):
            if not isinstance(value, int) or not 0 <= value <= MAX_INT64:
                raise FormatError(f"{name} должно быть целым от 0 до 2^63 − 1")
        if len(self.last_entry_hash) != crypto.HASH_SIZE:
            raise FormatError("last_entry_hash должен занимать 32 байта")
        return _BODY.pack(self.version, RECEIPT_KIND, self.participant_id.bytes, self.entry_count,
                          self.last_entry_hash, self.issued_at)

    def to_bytes(self) -> bytes:
        return self.body() + self.signature

    @classmethod
    def from_bytes(cls, data: bytes) -> "SyncReceipt":
        if len(data) != RECEIPT_SIZE:
            raise FormatError(f"квитанция должна занимать {RECEIPT_SIZE} байт")
        version, kind, pid, count, last_hash, issued = _BODY.unpack_from(data)
        if version != PROTOCOL_VERSION or kind != RECEIPT_KIND:
            raise FormatError("неизвестная версия или тип квитанции")
        return cls(uuid.UUID(bytes=pid), count, last_hash, issued, bytes(data[RECEIPT_BODY_SIZE:]), version)


def sign_receipt(node_key: ec.EllipticCurvePrivateKey, receipt: SyncReceipt, *, deterministic: bool = False) -> SyncReceipt:
    """Подписывает квитанцию ключом узла."""
    return replace(receipt, signature=crypto.sign(node_key, receipt.body(), deterministic=deterministic))


def receipt_signature_valid(receipt: SyncReceipt, node_public_key: bytes) -> bool:
    """Проверяет подпись узла на квитанции."""
    try:
        body = receipt.body()
    except FormatError:
        return False
    return crypto.verify(node_public_key, body, receipt.signature)
