"""Модель клиентского устройства для тестов узла: ключ, сертификат, журнал, подписанные запросы."""

from __future__ import annotations

import base64
import json
import uuid
from dataclasses import dataclass, field

from protocol import crypto
from protocol.formats import Certificate, JournalEntry, Transaction
from protocol.payment import create_payment


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


def signed_post(client, path: str, payload: dict, key, *, challenge=None, tamper=None, sync_key=None,
                headers: dict | None = None):
    """Получить вызов, подписать nonce ‖ SHA-256(тело) и отправить запрос.

    sync_key — подписать ту же строку ключом синхронизации (X-Sync-Signature);
    headers — дополнительные заголовки, например X-Key.
    """
    if challenge is None:
        challenge = client.post("/api/v1/challenges").json()
    body = json.dumps(payload).encode()
    nonce = base64.b64decode(challenge["nonce"])
    message = nonce + crypto.sha256(body)
    signature = crypto.sign(key, message)
    all_headers = {"X-Challenge-Id": challenge["challenge_id"], "X-Signature": b64(signature),
                   "Content-Type": "application/json"}
    if sync_key is not None:
        all_headers["X-Sync-Signature"] = b64(crypto.sign(sync_key, message))
    all_headers.update(headers or {})
    if tamper:
        body = tamper(body)
    return client.post(path, content=body, headers=all_headers)


@dataclass(eq=False)
class Device:
    name: str
    key: object = field(default_factory=crypto.generate_private_key)
    participant_id: uuid.UUID | None = None
    cert: Certificate | None = None
    node_public_key: bytes | None = None
    sent: list[Transaction] = field(default_factory=list)
    journal: list[JournalEntry] = field(default_factory=list)
    synced_up_to: int = -1  # последний подтвержденный узлом номер записи

    @property
    def public_key(self) -> bytes:
        return crypto.public_key_bytes(self.key)

    def register(self, client, code: str, reserve: int):
        response = signed_post(
            client, "/api/v1/participants/register",
            {"registration_code": code, "public_key": b64(self.public_key), "reserve_amount": reserve}, self.key,
        )
        if response.status_code == 200:
            body = response.json()
            self.participant_id = uuid.UUID(body["participant_id"])
            self.cert = Certificate.from_bytes(base64.b64decode(body["certificate"]["certificate"]))
            self.node_public_key = base64.b64decode(body["node_public_key"])
        return response

    # --- Платежи без сети --------------------------------------------------

    def pay(self, payee: "Device", amount: int, now: int, *, last: Transaction | None = ..., record: bool = True) -> Transaction:
        last_tx = (self.sent[-1] if self.sent else None) if last is ... else last
        tx = create_payment(self.key, self.cert, last_tx, payee_id=payee.participant_id, amount=amount, now=now)
        if record:
            self.sent.append(tx)
            self.record("out", tx.to_bytes(), now)
        return tx

    def receive(self, tx: Transaction, payer: "Device", now: int) -> None:
        self.record("in", tx.to_bytes(), now, payer.cert.to_bytes())

    def record(self, direction: str, tx_raw: bytes, now: int, payer_cert: bytes | None = None) -> JournalEntry:
        entry = JournalEntry.append(self.journal[-1] if self.journal else None, direction, tx_raw, now, payer_cert)
        self.journal.append(entry)
        return entry

    # --- Синхронизация ------------------------------------------------------

    def sync_payload(self, from_index: int | None = None, limit: int = 500, **extra) -> dict:
        start = self.synced_up_to + 1 if from_index is None else from_index
        entries = [entry_json(e) for e in self.journal[start : start + limit]]
        return {"participant_id": str(self.participant_id), "from_index": start, "entries": entries, **extra}

    def sync(self, client, from_index: int | None = None, limit: int = 500, **extra):
        response = signed_post(client, "/api/v1/sync", self.sync_payload(from_index, limit, **extra), self.key)
        if response.status_code == 200:
            body = response.json()
            if body["receipt"]["accepted_up_to_index"] is not None:
                self.synced_up_to = body["receipt"]["accepted_up_to_index"]
            if body.get("certificate"):
                self.cert = Certificate.from_bytes(base64.b64decode(body["certificate"]["certificate"]))
        return response


def entry_json(entry: JournalEntry) -> dict:
    data = {
        "index": entry.index,
        "direction": entry.direction,
        "tx": b64(entry.tx),
        "entry_hash": b64(entry.entry_hash),
        "recorded_at": entry.recorded_at,
    }
    if entry.payer_certificate:
        data["payer_certificate"] = b64(entry.payer_certificate)
    return data


def new_participant(app, name: str, deposit: int) -> tuple[uuid.UUID, str]:
    """Создать участника от имени администратора, вернуть идентификатор и код регистрации."""
    from app.services import participants

    with app.state.session_factory() as session:
        created = participants.create_participant(session, None, name, deposit)
    return created.participant.id, created.registration_code


def registered_device(app, client, name: str, deposit: int = 100_000, reserve: int = 50_000) -> Device:
    _, code = new_participant(app, name, deposit)
    device = Device(name)
    response = device.register(client, code, reserve)
    assert response.status_code == 200, response.text
    return device
