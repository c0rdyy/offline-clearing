"""Схемы запросов и ответов REST API (Pydantic v2).

Двоичные записи (ключи, сертификаты, транзакции, подписи) передаются в Base64
(стандартный алфавит, с '='). Время — секунды Unix, суммы — копейки.
"""

from __future__ import annotations

import base64
import uuid
from typing import Annotated, Literal

from pydantic import BaseModel, BeforeValidator, ConfigDict, Field, PlainSerializer

from protocol.formats import MAX_INT64


def _b64decode(value):
    if isinstance(value, bytes):
        return value
    if not isinstance(value, str):
        raise ValueError("ожидается строка Base64")
    try:
        return base64.b64decode(value, validate=True)
    except ValueError as exc:
        raise ValueError("строка не является Base64") from exc


Base64Bytes = Annotated[
    bytes,
    BeforeValidator(_b64decode),
    PlainSerializer(lambda b: base64.b64encode(b).decode("ascii"), return_type=str),
]
Amount = Annotated[int, Field(ge=1, le=MAX_INT64)]


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")


class ChallengeOut(BaseModel):
    challenge_id: uuid.UUID
    nonce: Base64Bytes
    expires_at: int


class RegisterIn(Strict):
    registration_code: str = Field(min_length=1, max_length=32)
    public_key: Base64Bytes
    reserve_amount: Amount
    sync_public_key: Base64Bytes | None = None


class CertificateInfo(BaseModel):
    certificate: Base64Bytes
    serial: int
    spend_cap: int
    valid_from: int
    valid_until: int


class RegisterOut(BaseModel):
    participant_id: uuid.UUID
    certificate: CertificateInfo
    node_public_key: Base64Bytes
    balance: int
    reserved: int


class SyncKeyIn(Strict):
    participant_id: uuid.UUID
    sync_public_key: Base64Bytes


class SyncKeyOut(BaseModel):
    participant_id: uuid.UUID
    sync_public_key: Base64Bytes


class TopUpIn(Strict):
    participant_id: uuid.UUID
    amount: Amount


class TopUpOut(BaseModel):
    certificate: CertificateInfo
    balance: int
    reserved: int


class EntryIn(Strict):
    index: int = Field(ge=0, le=MAX_INT64)
    direction: Literal["out", "in"]
    tx: Base64Bytes
    payer_certificate: Base64Bytes | None = None
    entry_hash: Base64Bytes
    recorded_at: int = Field(ge=0, le=MAX_INT64)


MAX_BATCH = 500


class SyncIn(Strict):
    participant_id: uuid.UUID
    from_index: int = Field(ge=0, le=MAX_INT64)
    entries: list[EntryIn] = Field(max_length=MAX_BATCH)
    # Последний сеанс клиринга, отчет о котором клиент уже получил: узел
    # пришлет исполненные транзакции участника из более поздних сеансов.
    known_clearing_run_id: int | None = Field(default=None, ge=0)
