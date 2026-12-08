"""Общие данные тестов: узел и участники с ключами и сертификатами."""

from __future__ import annotations

import uuid
from dataclasses import dataclass, field

import pytest

from protocol import crypto
from protocol.certificates import issue_certificate
from protocol.formats import Certificate, Transaction
from protocol.payment import create_payment

T0 = 1_765_000_000  # начало срока действия сертификатов в тестах
HOUR = 3600


@dataclass
class Participant:
    name: str
    id: uuid.UUID
    key: object
    cert: Certificate
    sent: list[Transaction] = field(default_factory=list)

    @property
    def last_tx(self) -> Transaction | None:
        return self.sent[-1] if self.sent else None

    def pay(self, payee: "Participant", amount: int, now: int = T0 + HOUR, cert: Certificate | None = None) -> Transaction:
        tx = create_payment(self.key, cert or self.cert, self.last_tx, payee_id=payee.id, amount=amount, now=now)
        self.sent.append(tx)
        return tx


class World:
    def __init__(self):
        self.node_key = crypto.generate_private_key()
        self.node_pub = crypto.public_key_bytes(self.node_key)
        self.serial = 0
        self.certs: dict[int, Certificate] = {}

    def issue(self, pid: uuid.UUID, pub: bytes, spend_cap: int, valid_from: int = T0, days: int = 7) -> Certificate:
        self.serial += 1
        cert = issue_certificate(
            self.node_key,
            serial=self.serial,
            participant_id=pid,
            public_key=pub,
            spend_cap=spend_cap,
            valid_from=valid_from,
            validity_days=days,
        )
        self.certs[cert.serial] = cert
        return cert

    def participant(self, name: str, spend_cap: int = 100_000) -> Participant:
        key = crypto.generate_private_key()
        pid = uuid.uuid4()
        cert = self.issue(pid, crypto.public_key_bytes(key), spend_cap)
        return Participant(name, pid, key, cert)


@pytest.fixture
def world() -> World:
    return World()
