"""Проверки платежей получателем и узлом (docs/02_Протокол.md, пп. 4.2, 4.3 и раздел 5)."""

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

CLOCK_SKEW = 10 * 60  # допустимое расхождение часов двух устройств, в секундах


class Rejected(Exception):
    """Запись не прошла проверку.

    check хранит номер проверки, code предназначен для программы, message для пользователя.
    """

    def __init__(self, check: int, code: str, message: str):
        super().__init__(f"[{check}] {code}: {message}")
        self.check = check
        self.code = code
        self.message = message


# =========================================================================
# Проверки получателя
# =========================================================================

@dataclass
class ReceiverJournal:
    """Сведения из журнала получателя, нужные для проверки повтора и порядка платежей."""

    tx_ids: set[uuid.UUID] = field(default_factory=set)
    last_by_payer: dict[uuid.UUID, Transaction] = field(default_factory=dict)

    def record(self, tx: Transaction) -> None:
        """Добавляет принятый платеж. Вызывается после записи в журнал."""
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
    """Выполняет девять проверок получателя. Сеть не нужна.

    payload может быть текстом QR-кода, его двоичным содержимым или уже разобранным кодом.
    Возвращает разобранный код или выбрасывает Rejected. Сообщать о приеме платежа можно только
    после того, как он записан в журнал.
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

    # 4. Сертификат действует и сейчас, и на момент создания платежа, с учетом допуска.
    _check_validity(cert, tx, now)

    # 5. Подпись плательщика.
    if not crypto.verify(cert.public_key, tx.body(), tx.signature):
        raise Rejected(5, "transaction_signature", "Подпись не сходится")

    # 6. Платеж адресован этому получателю.
    if tx.payee_id != own_id:
        raise Rejected(6, "wrong_payee", "Платеж адресован другому получателю")

    # 7. Сумма положительна, а накопленная сумма не превышает предел сертификата.
    if tx.amount <= 0 or tx.amount > tx.cumulative:
        raise Rejected(7, "invalid_amount", "Неверная сумма платежа")
    if tx.cumulative > cert.spend_cap:
        raise Rejected(7, "limit_exceeded", "Сумма превышает лимит плательщика")

    # 8. Транзакция еще не принималась.
    if tx.tx_id in journal.tx_ids:
        raise Rejected(8, "duplicate", "Этот платеж уже принят")

    # 9. Порядок номеров от этого плательщика. Если это первый его платеж у получателя,
    #    номер и накопленная сумма должны быть правдоподобны.
    last = journal.last_by_payer.get(tx.payer_id)
    if last is None:
        if not plausible_start(tx):
            raise Rejected(9, "chain_mismatch", "Платеж не продолжает предыдущие платежи плательщика")
    else:
        if tx.seq <= last.seq:
            raise Rejected(9, "sequence", "Нарушен порядок платежей плательщика")
        if not may_follow(last, tx):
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
    """Проверяет, что nxt идет в цепочке плательщика сразу после prev."""
    return (
        nxt.payer_id == prev.payer_id
        and nxt.seq == prev.seq + 1
        and nxt.prev_hash == prev.tx_hash
        and nxt.cumulative == prev.cumulative + nxt.amount
    )


def plausible_start(tx: Transaction) -> bool:
    """Проверяет, что платеж может быть самым ранним из известных у плательщика.

    У первого платежа prev_hash нулевой, а накопленная сумма равна сумме платежа. Если номер
    больше 1, до него было seq − 1 платежей не меньше 1 копейки каждый.
    """
    if tx.seq == 1:
        return tx.prev_hash == ZERO_HASH and tx.cumulative == tx.amount
    return tx.cumulative >= tx.amount + tx.seq - 1


def may_follow(prev: Transaction, nxt: Transaction) -> bool:
    """Проверяет, что nxt может стоять в цепочке плательщика после prev.

    Соседние номера должны точно продолжать друг друга. Если номера пропущены, prev_hash
    проверить нельзя, но накопленная сумма обязана вырасти хотя бы на сумму платежа и на
    1 копейку за каждый пропуск. Иначе плательщик мог бы пропустить номер и не учесть уже
    сделанные платежи.
    """
    if nxt.payer_id != prev.payer_id or nxt.seq <= prev.seq:
        return False
    if nxt.seq == prev.seq + 1:
        return continues(prev, nxt)
    skipped = nxt.seq - prev.seq - 1
    return nxt.cumulative >= prev.cumulative + nxt.amount + skipped


# =========================================================================
# Проверки узла
# =========================================================================

def check_record(tx_raw: bytes, cert: Certificate, node_public_key: bytes) -> Transaction:
    """Проверяет одну запись из присланного журнала и возвращает транзакцию.

    Непринятая запись не считается нарушением плательщика: подделать ее мог отправитель журнала.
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
    """Убирает повторы, сохраняя порядок первого появления.

    Повтором считается запись с тем же телом, даже если подпись другая: это одна и та же
    транзакция. Сравнивать по tx_id нельзя. Нарушитель может дать один tx_id двум разным платежам,
    и тогда один из них пропал бы вместе с доказательством.
    """
    seen: dict[bytes, Transaction] = {}
    for tx in transactions:
        seen.setdefault(tx.body(), tx)
    return list(seen.values())


DOUBLE_SPEND = "double_spend"
CHAIN_BREAK = "chain_break"
CAP_EXCEEDED = "cap_exceeded"
TX_ID_REUSE = "tx_id_reuse"


@dataclass(frozen=True)
class Violation:
    """Нарушение плательщика и подписанные им транзакции, которые это доказывают."""

    kind: str  # одна из констант выше
    payer_id: uuid.UUID
    seq: int
    evidence: tuple[Transaction, ...]


def detect_violations(
    transactions: Iterable[Transaction],
    certificates: Mapping[int, Certificate],
) -> list[Violation]:
    """Находит нарушения среди транзакций, которые уже прошли check_record.

    transactions содержит все известные узлу транзакции от любых отправителей, certificates
    содержит сертификаты этих транзакций по номеру. Пропуск номера нарушением не считается:
    недостающая запись может прийти позже. Но если накопленная сумма через пропуск не выросла
    на нужную величину, это разрыв цепочки.
    """
    unique = deduplicate(transactions)
    by_seq: dict[tuple[uuid.UUID, int], list[Transaction]] = defaultdict(list)
    by_tx_id: dict[tuple[uuid.UUID, uuid.UUID], list[Transaction]] = defaultdict(list)
    for tx in unique:
        if tx.cert_serial not in certificates:
            raise ValueError(f"нет сертификата {tx.cert_serial} для транзакции {tx.tx_id}")
        by_seq[(tx.payer_id, tx.seq)].append(tx)
        by_tx_id[(tx.payer_id, tx.tx_id)].append(tx)

    seqs_by_payer: dict[uuid.UUID, list[int]] = defaultdict(list)
    for payer, seq in by_seq:
        seqs_by_payer[payer].append(seq)

    violations: list[Violation] = []
    for payer in sorted(seqs_by_payer, key=str):
        seqs = sorted(seqs_by_payer[payer])
        for i, seq in enumerate(seqs):
            group = by_seq[(payer, seq)]
            if len(group) > 1:
                violations.append(Violation(DOUBLE_SPEND, payer, seq, tuple(group)))

            for tx in group:
                if tx.cumulative > certificates[tx.cert_serial].spend_cap:
                    violations.append(Violation(CAP_EXCEEDED, payer, seq, (tx,)))

            if i == 0:
                for tx in group:
                    if not plausible_start(tx):
                        violations.append(Violation(CHAIN_BREAK, payer, seq, (tx,)))
                continue
            previous = by_seq[(payer, seqs[i - 1])]
            for tx in group:
                if not any(may_follow(prev, tx) for prev in previous):
                    violations.append(Violation(CHAIN_BREAK, payer, seq, (*previous, tx)))

        for (p, tx_id), group in sorted(by_tx_id.items(), key=lambda item: str(item[0][1])):
            if p == payer and len(group) > 1:
                group = sorted(group, key=lambda t: t.seq)
                violations.append(Violation(TX_ID_REUSE, payer, group[0].seq, tuple(group)))
    return violations


# =========================================================================
# Цепочка записей журнала
# =========================================================================

class JournalChainError(Exception):
    """Цепочка журнала нарушена на записи index."""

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
    """Проверяет, что записи продолжают цепочку журнала без пропусков.

    prev_entry_hash и first_index описывают место, с которого начинается проверка: хеш последней
    подтвержденной узлом записи и номер следующей. Возвращает хеш последней записи.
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
