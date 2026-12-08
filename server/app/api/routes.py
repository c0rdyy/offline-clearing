"""REST API для клиентов: /api/v1 (docs/07_Архитектура.md, раздел 5)."""

from __future__ import annotations

import base64

from fastapi import APIRouter, Request

from protocol import PROTOCOL_VERSION, crypto
from protocol.certificates import DEFAULT_VALIDITY_DAYS

from .. import clock

router = APIRouter(prefix="/api/v1")


@router.get("/node")
def node_info(request: Request) -> dict:
    """Сведения об узле: открытый ключ, срок сертификата, время сервера."""
    settings = request.app.state.settings
    return {
        "protocol_version": PROTOCOL_VERSION,
        "node_public_key": base64.b64encode(crypto.public_key_bytes(settings.node_key)).decode(),
        "cert_validity_days": DEFAULT_VALIDITY_DAYS,
        "server_time": clock.now_ts(),
    }
