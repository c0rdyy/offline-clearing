"""Проверки получателя и узла (docs/02_Протокол.md, пп. 4.2, 4.3 и раздел 5)."""

from __future__ import annotations

import uuid
from collections import defaultdict
from dataclasses import dataclass, field
from typing import Iterable, Mapping, Sequence

from . import crypto
from .certificates import certificate_signature_valid
from .formats import (
    ZERO_HASH,
    Certificate,
    FormatError,
    JournalEntry,
    Transaction,
    TransactionCode,
    entry_hash,
)

CLOCK_SKEW = 10 * 60  # допустимое расхождение часов устройств, секунды


class Rejected(Exception):
    """Транзакция отклонена. code — машинный код, message — текст для пользователя."""

    def __init__(self, check: int, code: str, message: str):
        super().__init__(f"[{check}] {code}: {message}")
        self.check = check
        self.code = code
        self.message = message


# =========================================================================
# Получатель (п. 4.2)
# =========================================================================

@dataclass
class ReceiverJournal:
    """То, что получателю нужно знать из своего журнала для проверок 8 и 9."""

    tx_ids: set[uuid.UUID] = field(default_factory=set)
    last_by_payer: dict[uuid.UUID, Transaction] = field(default_factory=dict)

    def record(self, tx: Transaction) -> None:
        """Учесть принятую транзакцию. Вызывается после записи в журнал."""
        self.tx_ids.add(tx.tx_id)
        last = self.last_by_payer.get(tx.payer_id)
        if last is None or tx.seq > last.seq:
            self.last_by_payer[tx.payer_id] = tx


def verify_incoming(
    payload: str | bytes | TransactionCode,
    *,
    node_public_key: bytes,
    own_id: uuid.UUID,
    now: int,
    journal: ReceiverJournal,
) -> TransactionCode:
    """Выполнить 9 проверок получателя без сети.

    payload — текст QR-кода (Base64URL), его двоичное содержимое или уже
    разобранный код. Возвращает разобранный код при успехе, иначе Rejected.
    Получатель записывает транзакцию в журнал и вызывает journal.record(tx)
    до сообщения «Платеж принят».
    """
    # 1. Формат и версия.
    try:
        if isinstance(payload, str):
            code = TransactionCode.from_qr(payload)
        elif isinstance(payload, (bytes, bytearray)):
            code = TransactionCode.from_bytes(bytes(payload))
        else:
            code = payload
            code.transaction.body(), code.certificate.body()
    except FormatError as exc:
        raise Rejected(1, "format", "Код платежа поврежден или имеет неизвестный формат") from exc
    tx, cert = code.transaction, code.certificate

    # 2. Подпись узла на сертификате.
    if not certificate_signature_valid(cert, node_public_key):
        raise Rejected(2, "certificate_signature", "Сертификат плательщика выдан не этим узлом")

    # 3. Сертификат принадлежит плательщику и указан в транзакции.
    if cert.participant_id != tx.payer_id or cert.serial != tx.cert_serial:
        raise Rejected(3, "certificate_mismatch", "Сертификат не относится к этому платежу")

    # 4. Текущее время и created_at в сроке действия с учетом допуска.
    _check_validity(cert, tx, now)

    # 5. Подпись плательщика.
    if not crypto.verify(cert.public_key, tx.body(), tx.signature):
        raise Rejected(5, "transaction_signature", "Подпись не сходится")

    # 6. Платеж адресован этому получателю.
    if tx.payee_id != own_id:
        raise Rejected(6, "wrong_payee", "Платеж адресован другому получателю")

    # 7. amount > 0, amount ≤ cumulative ≤ spend_cap.
    if tx.amount <= 0 or tx.amount > tx.cumulative:
        raise Rejected(7, "invalid_amount", "Неверная сумма платежа")
    if tx.cumulative > cert.spend_cap:
        raise Rejected(7, "limit_exceeded", "Сумма превышает лимит плательщика")

    # 8. Транзакция еще не принималась.
    if tx.tx_id in journal.tx_ids:
        raise Rejected(8, "duplicate", "Этот платеж уже принят")

    # 9. Порядок номеров от этого плательщика.
    last = journal.last_by_payer.get(tx.payer_id)
    if last is not None:
        if tx.seq <= last.seq:
            raise Rejected(9, "sequence", "Нарушен порядок платежей плательщика")
        if tx.seq == last.seq + 1 and not continues(last, tx):
            raise Rejected(9, "chain_mismatch", "Платеж не продолжает предыдущие платежи плательщика")

    return code


def _check_validity(cert: Certificate, tx: Transaction, now: int) -> None:
    low, high = cert.valid_from - CLOCK_SKEW, cert.valid_until + CLOCK_SKEW
    for moment in (now, tx.created_at):
        if moment > high:
            raise Rejected(4, "certificate_expired", "Сертификат плательщика истек")
        if moment < low:
            raise Rejected(4, "certificate_not_yet_valid", "Сертификат плательщика еще не действует")


def continues(prev: Transaction, nxt: Transaction) -> bool:
    """nxt точно продолжает prev в цепочке плательщика."""
    return (
        nxt.payer_id == prev.payer_id
        and nxt.seq == prev.seq + 1
        and nxt.prev_hash == prev.tx_hash
        and nxt.cumulative == prev.cumulative + nxt.amount
    )


# =========================================================================
# Узел (п. 4.3)
# =========================================================================

def check_record(tx_raw: bytes, cert: Certificate, node_public_key: bytes) -> Transaction:
    """Проверить одну присланную запись: формат, сертификат, подпись, срок.

    Запись, не прошедшая проверку, отклоняется без обвинения плательщика:
    подделать ее мог отправитель журнала.
    """
    try:
        tx = Transaction.from_bytes(tx_raw)
    except FormatError as exc:
        raise Rejected(1, "format", "Запись повреждена") from exc
    if not certificate_signature_valid(cert, node_public_key):
        raise Rejected(2, "certificate_signature", "Сертификат выдан не этим узлом")
    if cert.participant_id != tx.payer_id or cert.serial != tx.cert_serial:
        raise Rejected(3, "certificate_mismatch", "Сертификат не относится к транзакции")
    if not (cert.valid_from - CLOCK_SKEW <= tx.created_at <= cert.valid_until + CLOCK_SKEW):
        raise Rejected(4, "certificate_expired", "Транзакция оформлена вне срока действия сертификата")
    if not crypto.verify(cert.public_key, tx.body(), tx.signature):
        raise Rejected(5, "transaction_signature", "Подпись транзакции неверна")
    if tx.amount <= 0 or tx.amount > tx.cumulative:
        raise Rejected(7, "invalid_amount", "Неверная сумма")
    return tx


def deduplicate(transactions: Iterable[Transaction]) -> list[Transaction]:
    """Исключить дубликаты по tx_hash, сохранив порядок первого появления."""
    seen: dict[bytes, Transaction] = {}
    for tx in transactions:
        seen.setdefault(tx.tx_hash, tx)
    return list(seen.values())


DOUBLE_SPEND = "double_spend"
CHAIN_BREAK = "chain_break"
CAP_EXCEEDED = "cap_exceeded"


@dataclass(frozen=True)
class Violation:
    kind: str  # double_spend, chain_break, cap_exceeded
    payer_id: uuid.UUID
    seq: int
    evidence: tuple[Transaction, ...]  # подписанные транзакции — доказательство


def detect_violations(
    transactions: Iterable[Transaction],
    certificates: Mapping[int, Certificate],
) -> list[Violation]:
    """Найти нарушения среди уже проверенных транзакций (check_record).

    transactions — все известные узлу транзакции, от любых отправителей;
    certificates — сертификаты по номеру. Пропуски номеров нарушением
    не считаются: недостающие записи могут прийти позже.
    """
    by_seq: dict[tuple[uuid.UUID, int], list[Transaction]] = defaultdict(list)
    for tx in deduplicate(transactions):
        group = by_seq[(tx.payer_id, tx.seq)]
        # Одна и та же подписанная запись (то же тело) не считается второй транзакцией.
        if all(other.body() != tx.body() for other in group):
            group.append(tx)

    violations: list[Violation] = []
    for (payer, seq), group in sorted(by_seq.items(), key=lambda item: (str(item[0][0]), item[0][1])):
        if len(group) > 1:
            violations.append(Violation(DOUBLE_SPEND, payer, seq, tuple(group)))

        for tx in group:
            cert = certificates.get(tx.cert_serial)
            if cert is not None and tx.cumulative > cert.spend_cap:
                violations.append(Violation(CAP_EXCEEDED, payer, seq, (tx,)))

        if seq == 1:
            for tx in group:
                if tx.prev_hash != ZERO_HASH or tx.cumulative != tx.amount:
                    violations.append(Violation(CHAIN_BREAK, payer, seq, (tx,)))
            continue
        previous = by_seq.get((payer, seq - 1))
        if not previous:
            continue
        for tx in group:
            if not any(continues(prev, tx) for prev in previous):
                violations.append(Violation(CHAIN_BREAK, payer, seq, (*previous, tx)))
    return violations


# =========================================================================
# Цепочка записей журнала (раздел 5)
# =========================================================================

class JournalChainError(Exception):
    def __init__(self, index: int, message: str):
        super().__init__(f"запись {index}: {message}")
        self.index = index
        self.message = message


def verify_journal_chain(
    entries: Sequence[JournalEntry],
    *,
    prev_entry_hash: bytes = ZERO_HASH,
    first_index: int = 0,
) -> bytes:
    """Проверить, что записи продолжают цепочку entry_hash без пропусков.

    prev_entry_hash и first_index берутся из sync_state узла (последняя
    подтвержденная запись), для первой синхронизации — нули. Возвращает
    entry_hash последней записи.
    """
    expected_index = first_index
    current = prev_entry_hash
    for entry in entries:
        if entry.index != expected_index:
            raise JournalChainError(entry.index, f"ожидался номер {expected_index}")
        computed = entry_hash(current, entry.direction, entry.tx_hash, entry.recorded_at)
        if computed != entry.entry_hash:
            raise JournalChainError(entry.index, "entry_hash не продолжает цепочку журнала")
        current = computed
        expected_index += 1
    return current
