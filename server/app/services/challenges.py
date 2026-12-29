"""Одноразовые вызовы и проверка подписи запросов.

Клиент подписывает строку nonce ‖ SHA-256(тело запроса). Подпись покрывает тело целиком,
а одноразовый nonce не дает отправить тот же запрос повторно.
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
    """Подпись запроса не принята."""

    status_code = 401


def create(db: Session) -> Challenge:
    """Создает вызов с ограниченным сроком действия."""
    with db.begin():
        challenge = Challenge(nonce=secrets.token_bytes(32), expires_at=clock.now_dt() + CHALLENGE_TTL)
        db.add(challenge)
    return challenge


def signed_message(nonce: bytes, body: bytes) -> bytes:
    """Возвращает строку, которую должен подписать клиент."""
    return nonce + crypto.sha256(body)


def consume(
    db: Session, challenge_id: uuid.UUID, public_key: bytes, body: bytes, signature: bytes,
    *, sync_proof: tuple[bytes, bytes] | None = None,
) -> None:
    """Проверяет подпись запроса и делает вызов недействительным.

    Вызов гасится в отдельной транзакции до выполнения операции. Поэтому подписанный запрос
    нельзя повторить, даже если сама операция закончится ошибкой.

    sync_proof содержит открытый ключ синхронизации и подпись той же строки этим ключом.
    Она доказывает, что у клиента есть закрытая часть.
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
