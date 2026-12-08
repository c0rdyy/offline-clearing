"""Квитанция синхронизации (docs/07_Архитектура.md, раздел 5).

Узел подписывает своим ключом факт приема журнала. Клиент хранит квитанцию
как доказательство того, что узел принял записи до указанного номера.

Двоичный формат (130 байт, big-endian):

| Поле | Байт | Содержание |
|---|---|---|
| version | 1 | Версия формата, сейчас 1 |
| kind | 1 | Тип записи: 0x52 ('R'), чтобы подпись квитанции нельзя было выдать за подпись другой записи |
| participant_id | 16 | Участник, приславший журнал |
| entry_count | 8 | Число принятых записей журнала: номер последней принятой + 1 (0 — записей нет) |
| last_entry_hash | 32 | entry_hash последней принятой записи (32 нуля, если записей нет) |
| issued_at | 8 | Время выдачи квитанции |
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
    participant_id: uuid.UUID
    entry_count: int
    last_entry_hash: bytes
    issued_at: int
    signature: bytes = field(default=bytes(crypto.SIGNATURE_SIZE), repr=False)
    version: int = PROTOCOL_VERSION

    @property
    def accepted_up_to_index(self) -> int | None:
        return self.entry_count - 1 if self.entry_count else None

    def body(self) -> bytes:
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
    return replace(receipt, signature=crypto.sign(node_key, receipt.body(), deterministic=deterministic))


def receipt_signature_valid(receipt: SyncReceipt, node_public_key: bytes) -> bool:
    try:
        body = receipt.body()
    except FormatError:
        return False
    return crypto.verify(node_public_key, body, receipt.signature)
