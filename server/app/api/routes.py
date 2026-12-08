"""REST API для клиентов: /api/v1 (docs/07_Архитектура.md, раздел 5)."""

from __future__ import annotations

import base64
import binascii
import uuid
from dataclasses import dataclass

from fastapi import APIRouter, Depends, Request
from pydantic import ValidationError
from sqlalchemy.orm import Session

from protocol import PROTOCOL_VERSION, crypto

from .. import clock
from ..db.models import Certificate
from ..db.session import get_db
from ..services import challenges, node_settings, registration, reserve, sync as sync_service
from ..services.challenges import AuthError
from ..services.errors import ServiceError
from . import schemas

router = APIRouter(prefix="/api/v1")

MAX_BODY = 1_000_000  # 500 записей журнала занимают около 300 Кбайт


@router.get("/node")
def node_info(request: Request, db: Session = Depends(get_db)) -> dict:
    """Сведения об узле: открытый ключ, срок сертификата, время сервера."""
    settings = request.app.state.settings
    return {
        "protocol_version": PROTOCOL_VERSION,
        "node_public_key": base64.b64encode(crypto.public_key_bytes(settings.node_key)).decode(),
        "cert_validity_days": node_settings.cert_validity_days(db),
        "server_time": clock.now_ts(),
    }


@router.post("/challenges", response_model=schemas.ChallengeOut)
def create_challenge(db: Session = Depends(get_db)):
    challenge = challenges.create(db)
    return schemas.ChallengeOut(
        challenge_id=challenge.id, nonce=challenge.nonce, expires_at=clock.to_ts(challenge.expires_at)
    )


# --- Подписанные запросы ---------------------------------------------------

@dataclass
class SignedRequest:
    body: bytes
    challenge_id: uuid.UUID
    signature: bytes

    def parse(self, model):
        try:
            return model.model_validate_json(self.body)
        except ValidationError as exc:
            first = exc.errors()[0]
            field = ".".join(str(p) for p in first.get("loc", ())) or "тело"
            raise ServiceError("invalid_request", f"Неверный формат запроса: {field}", status_code=422) from exc


async def signed_request(request: Request) -> SignedRequest:
    """Тело запроса и заголовки подписи X-Challenge-Id, X-Signature (Base64 r‖s)."""
    body = await request.body()
    if len(body) > MAX_BODY:
        raise ServiceError("too_large", "Слишком большой запрос", status_code=413)
    try:
        challenge_id = uuid.UUID(request.headers.get("X-Challenge-Id", ""))
        signature = base64.b64decode(request.headers.get("X-Signature", ""), validate=True)
    except (ValueError, binascii.Error) as exc:
        raise AuthError("missing_signature", "Запрос не подписан: нужны заголовки X-Challenge-Id и X-Signature") from exc
    return SignedRequest(body, challenge_id, signature)


def certificate_info(cert: Certificate) -> schemas.CertificateInfo:
    return schemas.CertificateInfo(
        certificate=cert.raw, serial=cert.serial, spend_cap=cert.spend_cap,
        valid_from=clock.to_ts(cert.valid_from), valid_until=clock.to_ts(cert.valid_until),
    )


# --- Регистрация -------------------------------------------------------------

@router.post("/participants/register", response_model=schemas.RegisterOut)
def register(request: Request, signed: SignedRequest = Depends(signed_request), db: Session = Depends(get_db)):
    data = signed.parse(schemas.RegisterIn)
    try:
        crypto.load_public_key(data.public_key)
    except crypto.CryptoError as exc:
        raise ServiceError("invalid_public_key", "Открытый ключ имеет неверный формат") from exc
    # Подпись новым ключом доказывает, что клиент владеет закрытым ключом.
    challenges.consume(db, signed.challenge_id, data.public_key, signed.body, signed.signature)
    node_key = request.app.state.settings.node_key
    result = registration.register(
        db, node_key, code=data.registration_code, public_key=data.public_key, reserve_amount=data.reserve_amount
    )
    return schemas.RegisterOut(
        participant_id=result.participant.id,
        certificate=certificate_info(result.certificate),
        node_public_key=crypto.public_key_bytes(node_key),
        balance=result.account.balance,
        reserved=result.account.reserved,
    )


# --- Синхронизация -----------------------------------------------------------

@router.post("/sync")
def sync(request: Request, signed: SignedRequest = Depends(signed_request), db: Session = Depends(get_db)):
    data = signed.parse(schemas.SyncIn)
    public_key = sync_service.load_public_key(db, data.participant_id)
    challenges.consume(db, signed.challenge_id, public_key, signed.body, signed.signature)
    result = sync_service.sync(
        db, request.app.state.settings.node_key,
        participant_id=data.participant_id,
        from_index=data.from_index,
        entries=[sync_service.EntryData(**dict(e)) for e in data.entries],
        known_clearing_run_id=data.known_clearing_run_id,
    )
    receipt = result.receipt
    status = result.participant.status.value
    return {
        "receipt": {
            "participant_id": str(receipt.participant_id),
            "accepted_up_to_index": receipt.accepted_up_to_index,
            "last_entry_hash": base64.b64encode(receipt.last_entry_hash).decode(),
            "issued_at": receipt.issued_at,
            "raw": base64.b64encode(receipt.to_bytes()).decode(),
        },
        "status": status,
        "status_message": sync_service.SUSPENDED_MESSAGE if status == "suspended" else None,
        "certificate": certificate_info(result.certificate).model_dump(mode="json") if result.certificate else None,
        "stored": result.stored,
        "duplicates": result.duplicates,
        "rejected": [{"index": r.index, "code": r.code, "message": r.message} for r in result.rejected],
        "clearing_report": result.report,
    }


# --- Пополнение резерва ------------------------------------------------------

@router.post("/reserve/top-up", response_model=schemas.TopUpOut)
def top_up(request: Request, signed: SignedRequest = Depends(signed_request), db: Session = Depends(get_db)):
    data = signed.parse(schemas.TopUpIn)
    public_key = sync_service.load_public_key(db, data.participant_id)
    challenges.consume(db, signed.challenge_id, public_key, signed.body, signed.signature)
    result = reserve.top_up(db, request.app.state.settings.node_key, data.participant_id, data.amount)
    return schemas.TopUpOut(
        certificate=certificate_info(result.certificate), balance=result.account.balance, reserved=result.account.reserved
    )
