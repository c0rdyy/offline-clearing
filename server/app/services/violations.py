"""Поиск нарушений при синхронизации.

После сохранения новых транзакций узел проверяет все известные ему платежи каждого
затронутого плательщика. Новое нарушение сохраняется вместе с транзакциями, которые его
доказывают, а плательщик приостанавливается.
"""

from __future__ import annotations

import uuid

from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import Session

from protocol.formats import Certificate as ProtoCertificate
from protocol.formats import Transaction as ProtoTransaction
from protocol.verify import detect_violations

from ..db import models as m

REASONS = {
    "double_spend": "повторное расходование",
    "chain_break": "разрыв цепочки платежей",
    "cap_exceeded": "превышение предела сертификата",
    "tx_id_reuse": "один tx_id у разных платежей",
}


def detect_for_payers(
    db: Session,
    payer_ids: set[uuid.UUID],
    *,
    detected_by: uuid.UUID | None,
    locked: dict[uuid.UUID, m.Participant],
) -> list[m.Violation]:
    """Находит и сохраняет новые нарушения, приостанавливает нарушителей.

    Строки плательщиков в базе должны быть уже заблокированы.
    """
    created: list[m.Violation] = []
    for payer_id in sorted(payer_ids, key=str):
        found = _detect(db, payer_id)
        for violation in found:
            row, is_new = _save(db, payer_id, violation, detected_by)
            if is_new:
                created.append(row)
        if any(v.participant_id == payer_id for v in created):
            payer = locked.get(payer_id) or db.get(m.Participant, payer_id, with_for_update=True)
            if payer.status != m.ParticipantStatus.suspended:
                kinds = sorted({REASONS[v.kind.value] for v in created if v.participant_id == payer_id})
                payer.status = m.ParticipantStatus.suspended
                payer.status_reason = "Выявлено нарушение: " + ", ".join(kinds)
    return created


def _detect(db: Session, payer_id: uuid.UUID):
    """Проверяет все известные узлу транзакции плательщика."""
    raws = list(db.scalars(select(m.Transaction.raw).where(m.Transaction.payer_id == payer_id)))
    if not raws:
        return []
    txs = [ProtoTransaction.from_bytes(raw) for raw in raws]
    serials = {tx.cert_serial for tx in txs}
    certs = {
        row.serial: ProtoCertificate.from_bytes(row.raw)
        for row in db.scalars(select(m.Certificate).where(m.Certificate.serial.in_(serials)))
    }
    return detect_violations(txs, certs)


def _save(db: Session, payer_id: uuid.UUID, violation, detected_by) -> tuple[m.Violation, bool]:
    """Сохраняет нарушение и доказательства. Второе значение показывает, новое ли оно."""
    kind = m.ViolationKind(violation.kind)
    inserted_id = db.scalar(
        insert(m.Violation)
        .values(participant_id=payer_id, kind=kind, seq=violation.seq, detected_by=detected_by,
                covered_reserve=0, covered_balance=0, covered_operator=0)
        .on_conflict_do_nothing()
        .returning(m.Violation.id)
    )
    row = db.scalar(
        select(m.Violation).where(m.Violation.participant_id == payer_id, m.Violation.kind == kind,
                                  m.Violation.seq == violation.seq)
    )
    # Для известного нарушения могли появиться новые доказательства, например третий платеж
    # с тем же номером.
    links = [{"violation_id": row.id, "tx_hash": tx.tx_hash} for tx in violation.evidence]
    db.execute(insert(m.ViolationTransaction).values(links).on_conflict_do_nothing())
    return row, inserted_id is not None
