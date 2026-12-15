"""Модели SQLAlchemy (docs/07_Архитектура.md, раздел 4).

Суммы хранятся в копейках (bigint), время в timestamptz, двоичные записи в bytea.
Уточнения по итогам проверки этапа A:
- дубликаты транзакций исключаются по хешу тела (body_hash, уникальный),
  а не по tx_id: один tx_id у двух разных платежей — нарушение tx_id_reuse;
- номер сертификата serial уникален по всей базе (первичный ключ),
  потому что узел ищет сертификат по нему;
- транзакция может входить в несколько нарушений (например, повторное
  расходование и разрыв цепочки), поэтому вместо поля violation_id
  используется таблица связей violation_transactions.
"""

from __future__ import annotations

import enum
import uuid
from datetime import datetime

from sqlalchemy import (
    BigInteger,
    CheckConstraint,
    DateTime,
    Enum,
    ForeignKey,
    Index,
    Integer,
    LargeBinary,
    MetaData,
    Sequence,
    String,
    Text,
    func,
    text,
)
from sqlalchemy.dialects.postgresql import JSONB, UUID
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column

# Единые имена ограничений, чтобы миграции Alembic были воспроизводимы.
NAMING = {
    "ix": "ix_%(column_0_label)s",
    "uq": "uq_%(table_name)s_%(column_0_name)s",
    "ck": "ck_%(table_name)s_%(constraint_name)s",
    "fk": "fk_%(table_name)s_%(column_0_name)s_%(referred_table_name)s",
    "pk": "pk_%(table_name)s",
}


class Base(DeclarativeBase):
    metadata = MetaData(naming_convention=NAMING)


def _enum(cls: type[enum.Enum], name: str) -> Enum:
    return Enum(cls, name=name, values_callable=lambda e: [m.value for m in e])


Timestamp = DateTime(timezone=True)


# --- Перечисления --------------------------------------------------------

class ClearingTrigger(str, enum.Enum):
    """Источник сеанса клиринга (docs/10_Автосинхронизация_и_клиринг.md, п. 4.3)."""

    manual = "manual"
    scheduled = "scheduled"


class ParticipantStatus(str, enum.Enum):
    pending = "pending"
    active = "active"
    suspended = "suspended"


class AccountKind(str, enum.Enum):
    participant = "participant"
    operator_compensation = "operator_compensation"


class ViolationKind(str, enum.Enum):
    double_spend = "double_spend"
    chain_break = "chain_break"
    cap_exceeded = "cap_exceeded"
    tx_id_reuse = "tx_id_reuse"


class LedgerKind(str, enum.Enum):
    deposit = "deposit"
    reserve = "reserve"
    clearing_debit = "clearing_debit"
    clearing_credit = "clearing_credit"
    violation_balance_debit = "violation_balance_debit"
    compensation = "compensation"


# --- Участники и счета ---------------------------------------------------

class Participant(Base):
    __tablename__ = "participants"
    __table_args__ = (
        CheckConstraint("octet_length(public_key) = 65", name="public_key_size"),
        CheckConstraint("status = 'pending' OR public_key IS NOT NULL", name="registered_has_key"),
        CheckConstraint("octet_length(sync_public_key) = 65", name="sync_public_key_size"),
        CheckConstraint("sync_public_key <> public_key", name="sync_key_differs"),
    )

    id: Mapped[uuid.UUID] = mapped_column(UUID(as_uuid=True), primary_key=True, default=uuid.uuid4)
    name: Mapped[str] = mapped_column(Text)
    public_key: Mapped[bytes | None] = mapped_column(LargeBinary, unique=True)
    # Ключ синхронизации: подписывает служебные запросы к узлу без Face ID,
    # денежные операции им не принимаются (docs/10, п. 2.3). NULL — ключ еще не привязан.
    sync_public_key: Mapped[bytes | None] = mapped_column(LargeBinary, unique=True)
    status: Mapped[ParticipantStatus] = mapped_column(
        _enum(ParticipantStatus, "participant_status"), default=ParticipantStatus.pending
    )
    status_reason: Mapped[str | None] = mapped_column(Text)
    registration_code_hash: Mapped[bytes | None] = mapped_column(LargeBinary, unique=True)
    registration_code_expires: Mapped[datetime | None] = mapped_column(Timestamp)
    created_at: Mapped[datetime] = mapped_column(Timestamp, server_default=func.now())


class Account(Base):
    __tablename__ = "accounts"
    __table_args__ = (
        CheckConstraint("reserved >= 0", name="reserved_nonnegative"),
        CheckConstraint("cleared_paid >= 0", name="cleared_paid_nonnegative"),
        # Счет возмещения оператора может уйти в минус: это выплаты за нарушителей.
        CheckConstraint("kind = 'operator_compensation' OR balance >= 0", name="balance_nonnegative"),
        CheckConstraint("(kind = 'participant') = (participant_id IS NOT NULL)", name="owner_matches_kind"),
        Index("uq_accounts_single_operator", "kind", unique=True,
              postgresql_where=text("kind = 'operator_compensation'")),
    )

    id: Mapped[uuid.UUID] = mapped_column(UUID(as_uuid=True), primary_key=True, default=uuid.uuid4)
    participant_id: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("participants.id"), unique=True)
    kind: Mapped[AccountKind] = mapped_column(_enum(AccountKind, "account_kind"))
    balance: Mapped[int] = mapped_column(BigInteger, default=0)
    reserved: Mapped[int] = mapped_column(BigInteger, default=0)
    cleared_paid: Mapped[int] = mapped_column(BigInteger, default=0)
    updated_at: Mapped[datetime] = mapped_column(Timestamp, server_default=func.now())


# --- Сертификаты и транзакции --------------------------------------------

certificate_serial_seq = Sequence("certificates_serial_seq", start=1)


class Certificate(Base):
    __tablename__ = "certificates"
    __table_args__ = (
        CheckConstraint("serial >= 1", name="serial_positive"),
        CheckConstraint("octet_length(raw) = 174", name="raw_size"),
        CheckConstraint("spend_cap >= 0", name="spend_cap_nonnegative"),
        CheckConstraint("valid_until > valid_from", name="validity_order"),
    )

    # serial — первичный ключ: номер уникален по всей базе, узел ищет сертификат по нему.
    serial: Mapped[int] = mapped_column(Integer, certificate_serial_seq, primary_key=True)
    participant_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"), index=True)
    spend_cap: Mapped[int] = mapped_column(BigInteger)
    valid_from: Mapped[datetime] = mapped_column(Timestamp)
    valid_until: Mapped[datetime] = mapped_column(Timestamp)
    raw: Mapped[bytes] = mapped_column(LargeBinary)
    issued_at: Mapped[datetime] = mapped_column(Timestamp, server_default=func.now())


class Transaction(Base):
    __tablename__ = "transactions"
    __table_args__ = (
        CheckConstraint("octet_length(tx_hash) = 32", name="tx_hash_size"),
        CheckConstraint("octet_length(body_hash) = 32", name="body_hash_size"),
        CheckConstraint("octet_length(raw) = 177", name="raw_size"),
        CheckConstraint("amount > 0 AND amount <= cumulative", name="amount_valid"),
        CheckConstraint("seq >= 1", name="seq_positive"),
        # Не уникальный: при повторном расходовании хранятся обе транзакции как доказательство.
        Index("ix_transactions_payer_seq", "payer_id", "seq"),
        Index("ix_transactions_uncleared", "cleared_run_id", postgresql_where=text("cleared_run_id IS NULL")),
    )

    tx_hash: Mapped[bytes] = mapped_column(LargeBinary, primary_key=True)
    # SHA-256 тела без подписи. Уникален: одно тело — одна транзакция,
    # даже если плательщик подписал его дважды (подпись ECDSA случайна).
    body_hash: Mapped[bytes] = mapped_column(LargeBinary, unique=True)
    tx_id: Mapped[uuid.UUID] = mapped_column(UUID(as_uuid=True), index=True)
    payer_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"))
    payee_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"), index=True)
    amount: Mapped[int] = mapped_column(BigInteger)
    cumulative: Mapped[int] = mapped_column(BigInteger)
    seq: Mapped[int] = mapped_column(BigInteger)
    prev_hash: Mapped[bytes] = mapped_column(LargeBinary)
    created_at: Mapped[datetime] = mapped_column(Timestamp)
    cert_serial: Mapped[int] = mapped_column(ForeignKey("certificates.serial"))
    raw: Mapped[bytes] = mapped_column(LargeBinary)
    first_submitted_by: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"))
    received_at: Mapped[datetime] = mapped_column(Timestamp, server_default=func.now())
    cleared_run_id: Mapped[int | None] = mapped_column(ForeignKey("clearing_runs.id"))


class SyncState(Base):
    __tablename__ = "sync_state"

    participant_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"), primary_key=True)
    # −1 — записей еще не принято, следующая ожидается с номером 0.
    last_entry_index: Mapped[int] = mapped_column(BigInteger, default=-1)
    last_entry_hash: Mapped[bytes] = mapped_column(LargeBinary, default=bytes(32))
    last_synced_at: Mapped[datetime | None] = mapped_column(Timestamp)


# --- Нарушения и задолженности -------------------------------------------

class Violation(Base):
    __tablename__ = "violations"
    __table_args__ = (Index("uq_violations_kind_seq", "participant_id", "kind", "seq", unique=True),)

    id: Mapped[int] = mapped_column(Integer, primary_key=True)
    participant_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"))
    kind: Mapped[ViolationKind] = mapped_column(_enum(ViolationKind, "violation_kind"))
    seq: Mapped[int] = mapped_column(BigInteger)
    detected_at: Mapped[datetime] = mapped_column(Timestamp, server_default=func.now())
    detected_by: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("participants.id"))
    covered_reserve: Mapped[int] = mapped_column(BigInteger, default=0)
    covered_balance: Mapped[int] = mapped_column(BigInteger, default=0)
    covered_operator: Mapped[int] = mapped_column(BigInteger, default=0)


class ViolationTransaction(Base):
    """Подписанные транзакции — доказательство нарушения."""

    __tablename__ = "violation_transactions"

    violation_id: Mapped[int] = mapped_column(ForeignKey("violations.id"), primary_key=True)
    tx_hash: Mapped[bytes] = mapped_column(ForeignKey("transactions.tx_hash"), primary_key=True)


class Debt(Base):
    __tablename__ = "debts"
    __table_args__ = (CheckConstraint("amount > 0", name="amount_positive"),)

    id: Mapped[int] = mapped_column(Integer, primary_key=True)
    participant_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"), index=True)
    violation_id: Mapped[int | None] = mapped_column(ForeignKey("violations.id"))
    run_id: Mapped[int] = mapped_column(ForeignKey("clearing_runs.id"))
    amount: Mapped[int] = mapped_column(BigInteger)
    created_at: Mapped[datetime] = mapped_column(Timestamp, server_default=func.now())


# --- Клиринг ---------------------------------------------------------------

class ClearingRun(Base):
    __tablename__ = "clearing_runs"
    __table_args__ = (
        # У сеанса по расписанию есть слот, у ручного нет; уникальный слот не дает
        # провести два сеанса за одно время расписания (docs/10, п. 4.3).
        CheckConstraint("(trigger = 'scheduled') = (scheduled_for IS NOT NULL)", name="scheduled_has_slot"),
    )

    id: Mapped[int] = mapped_column(Integer, primary_key=True)
    started_by: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("admins.id"))
    started_at: Mapped[datetime] = mapped_column(Timestamp)
    finished_at: Mapped[datetime | None] = mapped_column(Timestamp)
    tx_count: Mapped[int] = mapped_column(Integer, default=0)
    total_amount: Mapped[int] = mapped_column(BigInteger, default=0)
    status: Mapped[str] = mapped_column(String(16), default="running")
    trigger: Mapped[ClearingTrigger] = mapped_column(
        _enum(ClearingTrigger, "clearing_trigger"), default=ClearingTrigger.manual, server_default="manual"
    )
    scheduled_for: Mapped[datetime | None] = mapped_column(Timestamp, unique=True)


class ClearingPosition(Base):
    __tablename__ = "clearing_positions"
    __table_args__ = (CheckConstraint("net = received - paid", name="net_consistent"),)

    run_id: Mapped[int] = mapped_column(ForeignKey("clearing_runs.id"), primary_key=True)
    participant_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"), primary_key=True)
    paid: Mapped[int] = mapped_column(BigInteger)
    received: Mapped[int] = mapped_column(BigInteger)
    net: Mapped[int] = mapped_column(BigInteger)


class ClearingTransfer(Base):
    __tablename__ = "clearing_transfers"
    __table_args__ = (CheckConstraint("amount > 0", name="amount_positive"),)

    id: Mapped[int] = mapped_column(Integer, primary_key=True)
    run_id: Mapped[int] = mapped_column(ForeignKey("clearing_runs.id"), index=True)
    debtor_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"))
    creditor_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("participants.id"))
    amount: Mapped[int] = mapped_column(BigInteger)


class LedgerEntry(Base):
    """История движения средств: по ней восстанавливаются остатки счетов."""

    __tablename__ = "ledger_entries"
    __table_args__ = (CheckConstraint("amount > 0", name="amount_positive"),)

    id: Mapped[int] = mapped_column(BigInteger, primary_key=True)
    account_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("accounts.id"), index=True)
    kind: Mapped[LedgerKind] = mapped_column(_enum(LedgerKind, "ledger_kind"))
    amount: Mapped[int] = mapped_column(BigInteger)
    balance_after: Mapped[int] = mapped_column(BigInteger)
    reserved_after: Mapped[int] = mapped_column(BigInteger)
    run_id: Mapped[int | None] = mapped_column(ForeignKey("clearing_runs.id"))
    tx_hash: Mapped[bytes | None] = mapped_column(LargeBinary)
    admin_id: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("admins.id"))
    created_at: Mapped[datetime] = mapped_column(Timestamp, server_default=func.now())


# --- Вызовы, администраторы, настройки -----------------------------------

class Challenge(Base):
    __tablename__ = "challenges"
    __table_args__ = (CheckConstraint("octet_length(nonce) = 32", name="nonce_size"),)

    id: Mapped[uuid.UUID] = mapped_column(UUID(as_uuid=True), primary_key=True, default=uuid.uuid4)
    nonce: Mapped[bytes] = mapped_column(LargeBinary)
    expires_at: Mapped[datetime] = mapped_column(Timestamp)
    used_at: Mapped[datetime | None] = mapped_column(Timestamp)


class Admin(Base):
    __tablename__ = "admins"

    id: Mapped[uuid.UUID] = mapped_column(UUID(as_uuid=True), primary_key=True, default=uuid.uuid4)
    login: Mapped[str] = mapped_column(Text, unique=True)
    password_hash: Mapped[str] = mapped_column(Text)
    failed_attempts: Mapped[int] = mapped_column(Integer, default=0)
    locked_until: Mapped[datetime | None] = mapped_column(Timestamp)
    created_at: Mapped[datetime] = mapped_column(Timestamp, server_default=func.now())


class AdminAuditLog(Base):
    __tablename__ = "admin_audit_log"

    id: Mapped[int] = mapped_column(BigInteger, primary_key=True)
    admin_id: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("admins.id"))
    action: Mapped[str] = mapped_column(Text)
    details: Mapped[dict] = mapped_column(JSONB, default=dict)
    created_at: Mapped[datetime] = mapped_column(Timestamp, server_default=func.now())


class Setting(Base):
    __tablename__ = "settings"

    key: Mapped[str] = mapped_column(Text, primary_key=True)
    value: Mapped[str] = mapped_column(Text)
