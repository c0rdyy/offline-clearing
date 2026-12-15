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
from ..services.errors import Forbidden, ServiceError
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
        "next_clearing_at": next_clearing_ts(request, db),
    }


def next_clearing_ts(request: Request, db: Session) -> int | None:
    """Время следующего клиринга по расписанию (секунды Unix) или null, если расписание выключено."""
    slot = node_settings.next_clearing_at(db, request.app.state.settings.node_tz, clock.now_dt())
    db.rollback()
    return clock.to_ts(slot) if slot else None


@router.post("/challenges", response_model=schemas.ChallengeOut)
def create_challenge(db: Session = Depends(get_db)):
    challenge = challenges.create(db)
    return schemas.ChallengeOut(
        challenge_id=challenge.id, nonce=challenge.nonce, expires_at=clock.to_ts(challenge.expires_at)
    )


# --- Подписанные запросы ---------------------------------------------------

KEY_KINDS = ("payment", "sync")


@dataclass
class SignedRequest:
    body: bytes
    challenge_id: uuid.UUID
    signature: bytes
    key: str = "payment"  # заголовок X-Key: каким ключом подписан запрос
    sync_signature: bytes | None = None  # заголовок X-Sync-Signature

    def require_payment_key(self) -> None:
        """Операция с деньгами подтверждается только ключом платежей (Face ID), угроза У19."""
        if self.key != "payment":
            raise Forbidden("payment_key_required",
                            "Операцию нужно подтвердить ключом платежей (Face ID), ключ синхронизации для нее не подходит")

    def sync_proof(self, sync_public_key: bytes | None) -> tuple[bytes, bytes] | None:
        """Пара для проверки X-Sync-Signature, если в теле передан ключ синхронизации."""
        if sync_public_key is None:
            if self.sync_signature is not None:
                raise ServiceError("unexpected_sync_signature",
                                   "Заголовок X-Sync-Signature передан без ключа синхронизации в теле")
            return None
        if self.sync_signature is None:
            raise AuthError("missing_sync_signature",
                            "Нужна подпись ключом синхронизации в заголовке X-Sync-Signature")
        return sync_public_key, self.sync_signature

    def parse(self, model):
        try:
            return model.model_validate_json(self.body)
        except ValidationError as exc:
            first = exc.errors()[0]
            field = ".".join(str(p) for p in first.get("loc", ())) or "тело"
            raise ServiceError("invalid_request", f"Неверный формат запроса: {field}", status_code=422) from exc


async def signed_request(request: Request) -> SignedRequest:
    """Тело запроса и заголовки подписи.

    X-Challenge-Id и X-Signature (Base64 r‖s) обязательны. X-Key выбирает ключ
    для проверки: payment (по умолчанию, так работают приложения MVP) или sync.
    X-Sync-Signature (Base64) доказывает владение ключом синхронизации.
    """
    body = await request.body()
    if len(body) > MAX_BODY:
        raise ServiceError("too_large", "Слишком большой запрос", status_code=413)
    try:
        challenge_id = uuid.UUID(request.headers.get("X-Challenge-Id", ""))
        signature = base64.b64decode(request.headers.get("X-Signature", ""), validate=True)
    except (ValueError, binascii.Error) as exc:
        raise AuthError("missing_signature", "Запрос не подписан: нужны заголовки X-Challenge-Id и X-Signature") from exc
    key = request.headers.get("X-Key", "payment")
    if key not in KEY_KINDS:
        raise ServiceError("invalid_key_kind", "Заголовок X-Key принимает значения payment или sync")
    sync_signature = None
    if "X-Sync-Signature" in request.headers:
        try:
            sync_signature = base64.b64decode(request.headers["X-Sync-Signature"], validate=True)
        except (ValueError, binascii.Error) as exc:
            raise AuthError("bad_sync_signature", "Подпись ключом синхронизации имеет неверный формат") from exc
    return SignedRequest(body, challenge_id, signature, key, sync_signature)


def certificate_info(cert: Certificate) -> schemas.CertificateInfo:
    return schemas.CertificateInfo(
        certificate=cert.raw, serial=cert.serial, spend_cap=cert.spend_cap,
        valid_from=clock.to_ts(cert.valid_from), valid_until=clock.to_ts(cert.valid_until),
    )


# --- Регистрация -------------------------------------------------------------

@router.post("/participants/register", response_model=schemas.RegisterOut)
def register(request: Request, signed: SignedRequest = Depends(signed_request), db: Session = Depends(get_db)):
    signed.require_payment_key()
    data = signed.parse(schemas.RegisterIn)
    try:
        crypto.load_public_key(data.public_key)
    except crypto.CryptoError as exc:
        raise ServiceError("invalid_public_key", "Открытый ключ имеет неверный формат") from exc
    if data.sync_public_key is not None:
        registration.check_sync_key_format(data.sync_public_key, data.public_key)
    # Подпись новым ключом доказывает, что клиент владеет закрытым ключом;
    # X-Sync-Signature доказывает то же для ключа синхронизации.
    challenges.consume(db, signed.challenge_id, data.public_key, signed.body, signed.signature,
                       sync_proof=signed.sync_proof(data.sync_public_key))
    node_key = request.app.state.settings.node_key
    result = registration.register(
        db, node_key, code=data.registration_code, public_key=data.public_key, reserve_amount=data.reserve_amount,
        sync_public_key=data.sync_public_key,
    )
    return schemas.RegisterOut(
        participant_id=result.participant.id,
        certificate=certificate_info(result.certificate),
        node_public_key=crypto.public_key_bytes(node_key),
        balance=result.account.balance,
        reserved=result.account.reserved,
    )


@router.post("/participants/sync-key", response_model=schemas.SyncKeyOut)
def bind_sync_key(signed: SignedRequest = Depends(signed_request), db: Session = Depends(get_db)):
    """Привязать или заменить ключ синхронизации (участники, зарегистрированные до обновления)."""
    signed.require_payment_key()
    data = signed.parse(schemas.SyncKeyIn)
    public_key = sync_service.load_public_key(db, data.participant_id)
    registration.check_sync_key_format(data.sync_public_key, public_key)
    challenges.consume(db, signed.challenge_id, public_key, signed.body, signed.signature,
                       sync_proof=signed.sync_proof(data.sync_public_key))
    participant = registration.bind_sync_key(db, data.participant_id, data.sync_public_key)
    return schemas.SyncKeyOut(participant_id=participant.id, sync_public_key=data.sync_public_key)


# --- Синхронизация -----------------------------------------------------------

@router.post("/sync")
def sync(request: Request, signed: SignedRequest = Depends(signed_request), db: Session = Depends(get_db)):
    data = signed.parse(schemas.SyncIn)
    public_key = sync_service.load_public_key(db, data.participant_id, signed.key)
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
        "next_clearing_at": next_clearing_ts(request, db),
    }


# --- Пополнение резерва ------------------------------------------------------

@router.post("/reserve/top-up", response_model=schemas.TopUpOut)
def top_up(request: Request, signed: SignedRequest = Depends(signed_request), db: Session = Depends(get_db)):
    signed.require_payment_key()
    data = signed.parse(schemas.TopUpIn)
    public_key = sync_service.load_public_key(db, data.participant_id)
    challenges.consume(db, signed.challenge_id, public_key, signed.body, signed.signature)
    result = reserve.top_up(db, request.app.state.settings.node_key, data.participant_id, data.amount)
    return schemas.TopUpOut(
        certificate=certificate_info(result.certificate), balance=result.account.balance, reserved=result.account.reserved
    )
