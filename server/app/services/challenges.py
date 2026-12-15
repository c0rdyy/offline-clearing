"""Одноразовые вызовы и подпись запросов клиента (docs/07_Архитектура.md, раздел 5; угроза У18).

Клиент подписывает строку nonce ‖ SHA-256(тело HTTP-запроса) своим ключом.
Номер вызова и подпись передаются в заголовках X-Challenge-Id и X-Signature,
поэтому подпись покрывает тело запроса целиком, байт в байт.
"""

from __future__ import annotations

import secrets
import uuid
from datetime import timedelta

from sqlalchemy import select
from sqlalchemy.orm import Session

from protocol import crypto

from .. import clock
from ..db.models import Challenge
from .errors import ServiceError

CHALLENGE_TTL = timedelta(minutes=2)


class AuthError(ServiceError):
    status_code = 401


def create(db: Session) -> Challenge:
    with db.begin():
        challenge = Challenge(nonce=secrets.token_bytes(32), expires_at=clock.now_dt() + CHALLENGE_TTL)
        db.add(challenge)
    return challenge


def signed_message(nonce: bytes, body: bytes) -> bytes:
    return nonce + crypto.sha256(body)


def consume(
    db: Session, challenge_id: uuid.UUID, public_key: bytes, body: bytes, signature: bytes,
    *, sync_proof: tuple[bytes, bytes] | None = None,
) -> None:
    """Проверить подпись запроса и погасить вызов.

    Вызов гасится в отдельной транзакции до выполнения операции: даже если
    операция потом откажет, тот же подписанный запрос повторить нельзя.

    sync_proof — пара (открытый ключ синхронизации, подпись из X-Sync-Signature):
    та же строка nonce ‖ SHA-256(тело), подписанная ключом синхронизации,
    доказывает, что клиент владеет его закрытой частью (docs/10, раздел 2).
    """
    with db.begin():
        challenge = db.scalar(select(Challenge).where(Challenge.id == challenge_id).with_for_update())
        if challenge is None:
            raise AuthError("challenge_not_found", "Вызов не найден, запросите новый")
        if challenge.used_at is not None:
            raise AuthError("challenge_used", "Вызов уже использован, запросите новый")
        if challenge.expires_at <= clock.now_dt():
            raise AuthError("challenge_expired", "Срок вызова истек, запросите новый")
        if not crypto.verify(public_key, signed_message(challenge.nonce, body), signature):
            raise AuthError("bad_signature", "Подпись запроса неверна")
        if sync_proof is not None:
            sync_key, sync_signature = sync_proof
            if not crypto.verify(sync_key, signed_message(challenge.nonce, body), sync_signature):
                raise AuthError("bad_sync_signature", "Подпись ключом синхронизации неверна")
        challenge.used_at = clock.now_dt()
