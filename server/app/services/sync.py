"""Прием журнала участника.

Весь пакет обрабатывается в одной транзакции базы:

1. Проверяется, что пакет продолжает уже принятый журнал. Повторно присланные записи
   пропускаются.
2. Каждая новая запись проверяется. Непринятая запись не считается нарушением плательщика.
3. Новые транзакции сохраняются, повторы отбрасываются по хешу тела.
4. У плательщиков новых транзакций ищутся нарушения.
5. Выдается подписанная квитанция, а активному участнику еще и новый сертификат. К ответу
   прикладывается отчет о клиринге.

Подпись запроса проверяется раньше, в challenges.consume.
"""

from __future__ import annotations

import uuid
from dataclasses import dataclass, field

from cryptography.hazmat.primitives.asymmetric import ec
from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import Session

from protocol import crypto
from protocol.certificates import certificate_signature_valid
from protocol.formats import Certificate as ProtoCertificate
from protocol.formats import FormatError, JournalEntry, Transaction
from protocol.receipt import SyncReceipt, sign_receipt
from protocol.verify import JournalChainError, Rejected, check_record, verify_journal_chain

from .. import clock
from ..db import models as m
from . import certificates, ledger, reports, violations
from .challenges import AuthError
from .errors import Conflict, Forbidden, NotFound, ServiceError
from .participants import lock_participants


@dataclass
class EntryData:
    """Запись журнала из запроса."""

    index: int
    direction: str
    tx: bytes
    entry_hash: bytes
    recorded_at: int
    payer_certificate: bytes | None = None


@dataclass
class RejectedEntry:
    """Запись, которую узел не принял, и причина."""

    index: int
    code: str
    message: str


@dataclass
class SyncResult:
    """Результат синхронизации."""

    participant: m.Participant
    receipt: SyncReceipt
    certificate: m.Certificate | None
    rejected: list[RejectedEntry] = field(default_factory=list)
    stored: int = 0
    duplicates: int = 0
    new_violations: list[m.Violation] = field(default_factory=list)
    report: dict | None = None


SUSPENDED_MESSAGE = "Участник приостановлен: новый сертификат не выдается, обратитесь к оператору"


def load_public_key(db: Session, participant_id: uuid.UUID, key: str = "payment") -> bytes:
    """Возвращает открытый ключ участника, которым проверяется подпись запроса.

    key принимает значения заголовка X-Key: payment или sync.
    """
    row = db.execute(
        select(m.Participant.public_key, m.Participant.sync_public_key).where(m.Participant.id == participant_id)
    ).one_or_none()
    db.rollback()  # завершаем чтение, чтобы операция могла открыть свою транзакцию
    if row is None:
        raise NotFound("participant_not_found", "Участник не найден")
    public_key, sync_public_key = row
    if public_key is None:
        raise Forbidden("not_registered", "Участник еще не зарегистрирован")
    if key == "sync":
        if sync_public_key is None:
            raise AuthError("sync_key_not_set", "Ключ синхронизации не привязан, подпишите запрос ключом платежей")
        return sync_public_key
    return public_key


def sync(
    db: Session,
    node_key: ec.EllipticCurvePrivateKey,
    *,
    participant_id: uuid.UUID,
    from_index: int,
    entries: list[EntryData],
    known_clearing_run_id: int | None = None,
) -> SyncResult:
    """Принимает пакет записей журнала участника."""
    _check_batch_shape(from_index, entries)
    node_public_key = crypto.public_key_bytes(node_key)
    now = clock.now_dt()

    # Строки всех плательщиков пакета блокируются вместе со строкой участника, всегда в порядке id.
    # Единый порядок исключает взаимную блокировку, а две синхронизации с платежами одного
    # плательщика идут по очереди, и вторая при поиске нарушений видит данные первой.
    payer_ids = _payers_in_batch(entries)

    with db.begin():
        locked = {
            p.id: p
            for p in db.scalars(
                lock_participants(
                    select(m.Participant).where(m.Participant.id.in_(payer_ids | {participant_id}))
                    .order_by(m.Participant.id)
                )
            )
        }
        participant = locked.get(participant_id)
        if participant is None:
            raise NotFound("participant_not_found", "Участник не найден")
        if participant.status == m.ParticipantStatus.pending:
            raise Forbidden("not_registered", "Участник еще не зарегистрирован")
        state = db.get(m.SyncState, participant_id, with_for_update=True)

        new_entries = _new_entries(state, from_index, entries)
        result = SyncResult(participant=participant, receipt=None, certificate=None)  # type: ignore[arg-type]

        if new_entries:
            try:
                last_hash = verify_journal_chain(
                    [_journal_entry(e) for e in new_entries],
                    prev_entry_hash=state.last_entry_hash,
                    first_index=state.last_entry_index + 1,
                )
            except (JournalChainError, FormatError) as exc:
                index = getattr(exc, "index", None)
                raise Conflict("journal_chain", f"Запись журнала {index} не продолжает цепочку записей",
                               index=index) from exc

            accepted = _check_entries(db, participant, new_entries, node_public_key, result.rejected)
            result.stored, result.duplicates, stored_txs = _store(db, accepted, participant_id, now)
            result.new_violations = violations.detect_for_payers(
                db, {tx.payer_id for tx in stored_txs}, detected_by=participant_id, locked=locked
            )
            state.last_entry_index = new_entries[-1].index
            state.last_entry_hash = last_hash
        state.last_synced_at = now

        receipt = SyncReceipt(
            participant_id=participant_id,
            entry_count=state.last_entry_index + 1,
            last_entry_hash=state.last_entry_hash,
            issued_at=clock.to_ts(now),
        )
        result.receipt = sign_receipt(node_key, receipt)

        if participant.status == m.ParticipantStatus.active:
            account = ledger.account_for_update(db, participant_id)
            result.certificate = certificates.issue(db, node_key, participant, account)
        result.report = reports.clearing_report(db, participant_id, known_clearing_run_id)
    return result


# --- Шаги обработки -------------------------------------------------------

def _check_batch_shape(from_index: int, entries: list[EntryData]) -> None:
    """Проверяет, что номера записей идут подряд."""
    for offset, entry in enumerate(entries):
        if entry.index != from_index + offset:
            raise ServiceError("invalid_batch", "Номера записей пакета должны идти подряд, начиная с from_index")


def _payers_in_batch(entries: list[EntryData]) -> set[uuid.UUID]:
    """Собирает идентификаторы плательщиков из всех записей пакета."""
    payers = set()
    for entry in entries:
        if len(entry.tx) > 33:
            payers.add(uuid.UUID(bytes=entry.tx[17:33]))  # поле payer_id
    return payers


def _new_entries(state: m.SyncState, from_index: int, entries: list[EntryData]) -> list[EntryData]:
    """Отбрасывает уже принятые записи. Пакет должен продолжать принятый журнал."""
    expected = state.last_entry_index + 1
    if from_index > expected:
        raise Conflict("sync_gap", f"Узел ожидает записи начиная с номера {expected}", expected_from=expected)
    if from_index == expected:
        return entries
    # Клиент не получил прошлый ответ и прислал часть записей повторно.
    overlap = [e for e in entries if e.index == state.last_entry_index]
    if not overlap:
        return []  # все записи уже приняты
    if overlap[0].entry_hash != state.last_entry_hash:
        raise Conflict("journal_mismatch", "Журнал не совпадает с ранее принятым узлом",
                       expected_from=expected)
    return [e for e in entries if e.index > state.last_entry_index]


def _journal_entry(e: EntryData) -> JournalEntry:
    """Переводит запись из запроса в тип протокола."""
    if len(e.tx) != 177 or len(e.entry_hash) != 32:
        raise JournalChainError(e.index, "неверный размер записи")
    return JournalEntry(e.index, e.direction, e.tx, e.recorded_at, e.entry_hash, e.payer_certificate)


def _check_entries(
    db: Session, participant: m.Participant, entries: list[EntryData], node_public_key: bytes, rejected: list
) -> list[tuple[Transaction, bytes]]:
    """Проверяет записи и возвращает принятые. Отклоненные добавляет в rejected."""
    cert_cache: dict[int, ProtoCertificate | None] = {}
    known_participants: set[uuid.UUID] = set()
    accepted = []
    for entry in entries:
        try:
            tx = Transaction.from_bytes(entry.tx)
        except FormatError:
            rejected.append(RejectedEntry(entry.index, "format", "Запись повреждена"))
            continue
        own = tx.payer_id if entry.direction == "out" else tx.payee_id
        if own != participant.id:
            rejected.append(RejectedEntry(entry.index, "not_own_entry", "Транзакция не относится к этому участнику"))
            continue
        cert = _certificate(db, tx.cert_serial, node_public_key, cert_cache)
        if cert is None:
            rejected.append(RejectedEntry(entry.index, "unknown_certificate", "Сертификат плательщика не выдавался этим узлом"))
            continue
        try:
            check_record(entry.tx, cert, node_public_key)
        except Rejected as exc:
            rejected.append(RejectedEntry(entry.index, exc.code, exc.message))
            continue
        missing = {tx.payer_id, tx.payee_id} - known_participants
        if missing:
            found = set(db.scalars(select(m.Participant.id).where(m.Participant.id.in_(missing))))
            known_participants |= found
            if missing - found:
                rejected.append(RejectedEntry(entry.index, "unknown_participant", "Получатель платежа не зарегистрирован на узле"))
                continue
        accepted.append((tx, entry.tx))
    return accepted


def _certificate(db: Session, serial: int, node_public_key: bytes, cache: dict) -> ProtoCertificate | None:
    """Возвращает сертификат из базы узла: доверять присланному участником нельзя."""
    if serial not in cache:
        row = db.get(m.Certificate, serial)
        cert = ProtoCertificate.from_bytes(row.raw) if row else None
        # Подпись сертификата проверяется один раз, а не для каждой записи.
        cache[serial] = cert if cert and certificate_signature_valid(cert, node_public_key) else None
    return cache[serial]


def _store(db: Session, accepted, submitted_by: uuid.UUID, now) -> tuple[int, int, list[Transaction]]:
    """Сохраняет новые транзакции, повторы пропускает.

    Возвращает число сохраненных, число повторов и сами сохраненные транзакции.
    """
    if not accepted:
        return 0, 0, []
    rows, seen_bodies = [], set()
    for tx, raw in accepted:
        body_hash = crypto.sha256(tx.body())
        if body_hash in seen_bodies:
            continue
        seen_bodies.add(body_hash)
        rows.append(dict(
            tx_hash=crypto.sha256(raw), body_hash=body_hash, tx_id=tx.tx_id, payer_id=tx.payer_id,
            payee_id=tx.payee_id, amount=tx.amount, cumulative=tx.cumulative, seq=tx.seq, prev_hash=tx.prev_hash,
            created_at=clock.to_dt(tx.created_at), cert_serial=tx.cert_serial, raw=raw,
            first_submitted_by=submitted_by, received_at=now,
        ))
    inserted = set(db.scalars(
        insert(m.Transaction).values(rows).on_conflict_do_nothing().returning(m.Transaction.tx_hash)
    ))
    stored = [tx for tx, raw in accepted if crypto.sha256(raw) in inserted]
    return len(inserted), len(accepted) - len(inserted), stored
