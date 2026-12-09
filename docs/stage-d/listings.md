# Листинги ключевых функций

Собраны скриптом из репозитория `c0rdyy/offline-clearing` (этап D4). Номер строки указывает на начало функции в файле.

## Листинг 1. Оформление платежа (эталон, п. 4.1)

`protocol/payment.py`, строка 32

```python
def create_payment(
    key: ec.EllipticCurvePrivateKey,
    cert: Certificate,
    last_tx: Transaction | None,
    *,
    payee_id: uuid.UUID,
    amount: int,
    now: int,
    tx_id: uuid.UUID | None = None,
    deterministic: bool = False,
) -> Transaction:
    """Проверить условия п. 4.1 и подписать новую транзакцию.

    last_tx — последняя собственная исходящая транзакция плательщика
    (под любым сертификатом) или None, если платежей еще не было.
    """
    if crypto.public_key_bytes(key) != cert.public_key:
        raise PaymentError("wrong_key", "Ключ устройства не совпадает с ключом сертификата")
    if last_tx is not None and last_tx.payer_id != cert.participant_id:
        raise PaymentError("wrong_history", "Предыдущая транзакция принадлежит другому участнику")
    if not isinstance(amount, int) or amount <= 0:
        raise PaymentError("invalid_amount", "Сумма должна быть больше нуля")
    if now < cert.valid_from:
        raise PaymentError("certificate_not_yet_valid", "Срок действия сертификата еще не наступил")
    if now > cert.valid_until:
        raise PaymentError("certificate_expired", "Сертификат истек, выполните синхронизацию")

    if last_tx is None:
        seq, prev_hash, cumulative = 1, ZERO_HASH, amount
    else:
        seq = last_tx.seq + 1
        prev_hash = last_tx.tx_hash
        cumulative = last_tx.cumulative + amount
    if cumulative > cert.spend_cap:
        raise PaymentError("limit_exceeded", "Сумма превышает остаток лимита")

    tx = Transaction(
        tx_id=tx_id or uuid.uuid4(),
        payer_id=cert.participant_id,
        payee_id=payee_id,
        amount=amount,
        seq=seq,
        cumulative=cumulative,
        prev_hash=prev_hash,
        created_at=now,
        cert_serial=cert.serial,
    )
    return tx.with_signature(crypto.sign(key, tx.body(), deterministic=deterministic))
```

## Листинг 2. Девять проверок получателя (п. 4.2)

`protocol/verify.py`, строка 54

```python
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
    #    Без предыдущих платежей номер и накопленная сумма должны быть правдоподобны.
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
```

## Листинг 3. Проверка записи узлом

`protocol/verify.py`, строка 177

```python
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
```

## Листинг 4. Выявление нарушений (п. 4.3, US-14)

`protocol/verify.py`, строка 228

```python
def detect_violations(
    transactions: Iterable[Transaction],
    certificates: Mapping[int, Certificate],
) -> list[Violation]:
    """Найти нарушения среди уже проверенных транзакций (check_record).

    transactions — все известные узлу транзакции, от любых отправителей;
    certificates — сертификаты по номеру, для каждой транзакции обязателен.
    Пропуск номера сам по себе нарушением не считается: недостающие записи
    могут прийти позже. Но накопленная сумма через пропуск обязана вырасти
    (may_follow), иначе это разрыв цепочки.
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
```

## Листинг 5. Синхронизация журнала на узле

`server/app/services/sync.py`, строка 83

```python
def sync(
    db: Session,
    node_key: ec.EllipticCurvePrivateKey,
    *,
    participant_id: uuid.UUID,
    from_index: int,
    entries: list[EntryData],
    known_clearing_run_id: int | None = None,
) -> SyncResult:
    _check_batch_shape(from_index, entries)
    node_public_key = crypto.public_key_bytes(node_key)
    now = clock.now_dt()

    # Плательщики пакета: их строки блокируются вместе со своей, в порядке id.
    # Так две синхронизации с транзакциями одного плательщика выполняются
    # по очереди, и вторая видит транзакции первой при поиске нарушений.
    payer_ids = _payers_in_batch(entries)

    with db.begin():
        locked = {
            p.id: p
            for p in db.scalars(
                select(m.Participant).where(m.Participant.id.in_(payer_ids | {participant_id}))
                .order_by(m.Participant.id).with_for_update()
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
```

## Листинг 6. Сеанс клиринга (T-8)

`server/app/services/clearing.py`, строка 35

```python
def run_clearing(db: Session, admin_id: uuid.UUID | None) -> m.ClearingRun:
    now = clock.now_dt()
    with db.begin():
        db.execute(text("SELECT pg_advisory_xact_lock(:key)"), {"key": CLEARING_LOCK})
        run = m.ClearingRun(started_by=admin_id, started_at=now, status="running", tx_count=0, total_amount=0)
        db.add(run)
        db.flush()

        # Одной командой отмечаем транзакции сеанса. Транзакции, сохраненные
        # параллельной синхронизацией после этого момента, войдут в следующий сеанс.
        tx_count = db.execute(
            update(m.Transaction).where(m.Transaction.cleared_run_id.is_(None)).values(cleared_run_id=run.id)
        ).rowcount

        positions = _positions(db, run.id)
        if sum(p.net for p in positions.values()) != 0:
            raise ServiceError("clearing_unbalanced", "Сумма нетто-позиций не равна нулю, сеанс отменен", status_code=500)

        _execute(db, run.id, positions)
        for debtor, creditor, amount in transfers(positions.values()):
            db.add(m.ClearingTransfer(run_id=run.id, debtor_id=debtor, creditor_id=creditor, amount=amount))
        for p in positions.values():
            db.add(m.ClearingPosition(run_id=run.id, participant_id=p.participant_id, paid=p.paid,
                                      received=p.received, net=p.net))

        run.tx_count = tx_count
        run.total_amount = sum(p.paid for p in positions.values())
        run.finished_at = clock.now_dt()
        run.status = "finished"
        audit.record(db, admin_id, "clearing_run", run_id=run.id, tx_count=tx_count, total_amount=run.total_amount)
    return run
```

## Листинг 7. Проводки клиринга

`server/app/services/clearing.py`, строка 83

```python
def _execute(db: Session, run_id: int, positions: dict[uuid.UUID, Position]) -> None:
    """Проводки по счетам: должнику — списание нетто-позиции, кредитору — зачисление."""
    if not positions:
        return
    accounts = {
        a.participant_id: a
        for a in db.scalars(
            select(m.Account).where(m.Account.participant_id.in_(positions)).order_by(m.Account.id).with_for_update()
        )
    }
    operator = None
    for pid in sorted(positions, key=str):
        p, account = positions[pid], accounts[pid]
        # Предел сертификата cleared_paid + reserved не уменьшается ни у кого.
        account.cleared_paid += p.paid
        if p.net > 0:
            ledger.apply(db, account, m.LedgerKind.clearing_credit, p.net, balance_delta=p.net, run_id=run_id)
        elif p.net < 0:
            operator = _cover_debit(db, run_id, account, -p.net, operator)
        else:
            account.updated_at = clock.now_dt()
```

## Листинг 8. Покрытие обязательств нарушителя

`server/app/services/clearing.py`, строка 106

```python
def _cover_debit(db: Session, run_id: int, account: m.Account, amount: int, operator: m.Account | None):
    """Покрыть отрицательную позицию: резерв, затем свободный остаток, затем оператор с задолженностью."""
    from_reserve = min(account.reserved, amount)
    from_balance = min(account.balance, amount - from_reserve)
    from_operator = amount - from_reserve - from_balance

    if from_reserve:
        ledger.apply(db, account, m.LedgerKind.clearing_debit, from_reserve, reserved_delta=-from_reserve, run_id=run_id)
    if from_balance:
        ledger.apply(db, account, m.LedgerKind.violation_balance_debit, from_balance, balance_delta=-from_balance, run_id=run_id)

    violation = db.scalar(
        select(m.Violation).where(m.Violation.participant_id == account.participant_id).order_by(m.Violation.id).limit(1)
    )
    if from_operator:
        operator = operator or ledger.operator_account_for_update(db)
        ledger.apply(db, operator, m.LedgerKind.compensation, from_operator, balance_delta=-from_operator, run_id=run_id)
        db.add(m.Debt(participant_id=account.participant_id, violation_id=violation.id if violation else None,
                      run_id=run_id, amount=from_operator))
    if violation is not None:
        violation.covered_reserve += from_reserve
        violation.covered_balance += from_balance
        violation.covered_operator += from_operator
    return operator
```

## Листинг 9. Итоговые переводы

`server/app/services/clearing.py`, строка 132

```python
def transfers(positions) -> list[tuple[uuid.UUID, uuid.UUID, int]]:
    """Перечень итоговых переводов: долг очередного должника гасится зачислениями очередным кредиторам.

    Переводов не больше, чем участников с ненулевой позицией, минус один.
    """
    debtors = sorted(((p.participant_id, -p.net) for p in positions if p.net < 0), key=lambda x: (-x[1], str(x[0])))
    creditors = sorted(((p.participant_id, p.net) for p in positions if p.net > 0), key=lambda x: (-x[1], str(x[0])))
    result = []
    i = j = 0
    debt = debtors[0][1] if debtors else 0
    credit = creditors[0][1] if creditors else 0
    while i < len(debtors) and j < len(creditors):
        amount = min(debt, credit)
        result.append((debtors[i][0], creditors[j][0], amount))
        debt -= amount
        credit -= amount
        if debt == 0:
            i += 1
            debt = debtors[i][1] if i < len(debtors) else 0
        if credit == 0:
            j += 1
            credit = creditors[j][1] if j < len(creditors) else 0
    return result
```

## Листинг 10. Оформление платежа (Swift)

`client/OfflineClearingKit/Sources/ClearingProtocol/Payment.swift`, строка 66

```swift
/// Проверить условия п. 4.1 и подписать новую транзакцию.
///
/// lastTransaction — последняя собственная исходящая транзакция плательщика
/// (под любым сертификатом) или nil, если платежей еще не было.
public func createPayment(
    signer: TransactionSigner,
    certificate cert: Certificate,
    lastTransaction last: Transaction?,
    payeeId: UUID,
    amount: Int64,
    now: Int64,
    txId: UUID = UUID()
) throws -> Transaction {
    guard signer.publicKey == cert.publicKey else {
        throw PaymentError(.wrongKey, "Ключ устройства не совпадает с ключом сертификата")
    }
    if let last, last.payerId != cert.participantId {
        throw PaymentError(.wrongHistory, "Предыдущая транзакция принадлежит другому участнику")
    }
    guard amount > 0 else { throw PaymentError(.invalidAmount, "Сумма должна быть больше нуля") }
    guard now >= cert.validFrom else {
        throw PaymentError(.certificateNotYetValid, "Срок действия сертификата еще не наступил")
    }
    guard now <= cert.validUntil else {
        throw PaymentError(.certificateExpired, "Сертификат истек, выполните синхронизацию")
    }

    let seq: UInt32
    let prevHash: Data
    let cumulative: Int64
    if let last {
        guard last.seq < UInt32.max else { throw PaymentError(.wrongHistory, "Номера транзакций исчерпаны") }
        seq = last.seq + 1
        prevHash = try last.txHash()
        let (sum, overflow) = last.cumulative.addingReportingOverflow(amount)
        guard !overflow else { throw PaymentError(.limitExceeded, "Сумма превышает остаток лимита") }
        cumulative = sum
    } else {
        seq = 1
        prevHash = zeroHash
        cumulative = amount
    }
    guard cumulative <= cert.spendCap else {
        throw PaymentError(.limitExceeded, "Сумма превышает остаток лимита")
    }

    var tx = Transaction(txId: txId, payerId: cert.participantId, payeeId: payeeId, amount: amount, seq: seq,
                         cumulative: cumulative, prevHash: prevHash, createdAt: now, certSerial: cert.serial)
    let signature = try signer.sign(try tx.body())
    guard signature.count == ProtocolCrypto.signatureSize else { throw FormatError("подпись должна занимать 64 байта") }
    tx.signature = ProtocolCrypto.normalizeLowS(signature)
    return tx
}
```

## Листинг 11. Проверки получателя (Swift)

`client/OfflineClearingKit/Sources/ClearingProtocol/Verify.swift`, строка 79

```swift
public func verifyIncoming(code: TransactionCode, nodePublicKey: Data, ownId: UUID, now: Int64,
                           journal: ReceiverJournal) throws -> TransactionCode {
    let tx = code.transaction, cert = code.certificate

    // 1. Формат и версия.
    let txBody: Data
    do {
        txBody = try tx.body()
        _ = try cert.body()
        guard tx.version == protocolVersion, cert.version == protocolVersion,
              tx.signature.count == ProtocolCrypto.signatureSize,
              cert.signature.count == ProtocolCrypto.signatureSize else { throw FormatError("версия") }
    } catch {
        throw Rejected(1, .format, "Код платежа поврежден или имеет неизвестный формат")
    }

    // 2. Подпись узла на сертификате.
    guard cert.signatureValid(nodePublicKey: nodePublicKey) else {
        throw Rejected(2, .certificateSignature, "Сертификат плательщика выдан не этим узлом")
    }

    // 3. Сертификат принадлежит плательщику и указан в транзакции.
    guard cert.participantId == tx.payerId, cert.serial == tx.certSerial else {
        throw Rejected(3, .certificateMismatch, "Сертификат не относится к этому платежу")
    }

    // 4. Текущее время и created_at в сроке действия с учетом допуска.
    let low = cert.validFrom - clockSkew, high = cert.validUntil.addingReportingOverflow(clockSkew)
    let upper = high.overflow ? Int64.max : high.partialValue
    for moment in [now, tx.createdAt] {
        if moment > upper { throw Rejected(4, .certificateExpired, "Сертификат плательщика истек") }
        if moment < low { throw Rejected(4, .certificateNotYetValid, "Сертификат плательщика еще не действует") }
    }

    // 5. Подпись плательщика.
    guard ProtocolCrypto.verify(publicKey: cert.publicKey, message: txBody, signature: tx.signature) else {
        throw Rejected(5, .transactionSignature, "Подпись не сходится")
    }

    // 6. Платеж адресован этому получателю.
    guard tx.payeeId == ownId else { throw Rejected(6, .wrongPayee, "Платеж адресован другому получателю") }

    // 7. amount > 0, amount ≤ cumulative ≤ spend_cap.
    guard tx.amount > 0, tx.amount <= tx.cumulative else {
        throw Rejected(7, .invalidAmount, "Неверная сумма платежа")
    }
    guard tx.cumulative <= cert.spendCap else {
        throw Rejected(7, .limitExceeded, "Сумма превышает лимит плательщика")
    }

    // 8. Транзакция еще не принималась.
    guard !journal.txIds.contains(tx.txId) else { throw Rejected(8, .duplicate, "Этот платеж уже принят") }

    // 9. Порядок номеров от этого плательщика.
    if let last = journal.lastByPayer[tx.payerId] {
        guard tx.seq > last.seq else { throw Rejected(9, .sequence, "Нарушен порядок платежей плательщика") }
        guard mayFollow(last, tx) else {
            throw Rejected(9, .chainMismatch, "Платеж не продолжает предыдущие платежи плательщика")
        }
    } else if !plausibleStart(tx) {
        throw Rejected(9, .chainMismatch, "Платеж не продолжает предыдущие платежи плательщика")
    }

    return code
}
```

## Листинг 12. Ключ в Secure Enclave

`client/OfflineClearingKit/Sources/ClientCrypto/DeviceKey.swift`, строка 149

```swift
    /// Создать новый ключ. Если ключ уже есть, бросает alreadyExists:
    /// заменить ключ зарегистрированного участника нельзя, только удалить явно.
    @discardableResult
    public func create() throws -> DeviceKey {
        guard try store.read(Self.account) == nil else { throw DeviceKeyError.alreadyExists }
        switch kindToCreate {
        case .secureEnclave?:
            #if canImport(Security) && canImport(CryptoKit)
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &error
            ) else {
                throw error!.takeRetainedValue() as Error
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            try store.write(Data([DeviceKeyKind.secureEnclave.rawValue]) + key.dataRepresentation, for: Self.account)
            return .secureEnclave(key)
            #else
            throw DeviceKeyError.secureEnclaveUnavailable
            #endif
        case .software?:
            let key = P256.Signing.PrivateKey()
            try store.write(Data([DeviceKeyKind.software.rawValue]) + key.rawRepresentation, for: Self.account)
            return .software(key)
        case nil:
            throw DeviceKeyError.secureEnclaveUnavailable
        }
    }
```

## Листинг 13. Прием платежа и запись в журнал

`client/OfflineClearingKit/Sources/ClientJournal/Receiver.swift`, строка 29

```swift
    /// Проверить отсканированный код и записать платеж. Возвращает управление только
    /// после записи в журнал; при отказе бросает Rejected с причиной для пользователя.
    public func accept(qr: String, now: Int64) throws -> IncomingPayment {
        let code = try verifyIncoming(qr: qr, nodePublicKey: nodePublicKey, ownId: ownId, now: now,
                                      journal: try journal.receiverJournal())
        let record: JournalRecord
        do {
            record = try journal.appendIncoming(code, recordedAt: now)
        } catch JournalError.duplicateTransaction {
            throw Rejected(8, .duplicate, "Этот платеж уже принят")
        }
        return IncomingPayment(code: code, record: record)
    }
```

## Листинг 14. Синхронизация на клиенте

`client/OfflineClearingKit/Sources/ClientNetwork/Sync.swift`, строка 197

```swift
    /// Передать журнал, проверить квитанции, сохранить новый сертификат и отчет.
    ///
    /// Журнал (SwiftData) читается и меняется только на главном потоке; запрос к узлу
    /// идет в фоне, подпись запроса тоже (внутри NodeClient).
    @MainActor
    public func run(profile: ParticipantProfile, signer: TransactionSigner,
                    now: Int64 = Int64(Date().timeIntervalSince1970)) async throws -> SyncOutcome {
        var outcome = SyncOutcome()
        var current = state.load()
        var from = try firstUnconfirmedIndex()
        var restartedAfterGap = false
        var last: SyncResponse?

        while true {
            let batch = Array(try journal.records(from: from).prefix(batchSize))
            let request = SyncRequest(participantId: profile.participantId, fromIndex: from,
                                      entries: batch.map { SyncEntry($0.entry) },
                                      knownClearingRunId: current.knownClearingRunId)
            let response: SyncResponse
            do {
                response = try await transport.sync(request, signer: signer)
            } catch let NodeClientError.syncGap(expected, _) where expected < from && !restartedAfterGap {
                // Узел потерял часть принятых записей (например, восстановлен из копии):
                // отправляем еще раз с номера, который он ждет.
                restartedAfterGap = true
                from = expected
                continue
            }
            outcome.batches += 1
            outcome.sentEntries += batch.count
            outcome.stored += response.stored
            outcome.duplicates += response.duplicates
            outcome.rejected += response.rejected

            let receipt = try check(response.receipt.raw, profile: profile)
            outcome.receipt = receipt
            outcome.acceptedCount = receipt.entryCount
            current.lastReceipt = response.receipt.raw
            last = response

            let total = Int64(try journal.records().count)
            if receipt.entryCount <= from || receipt.entryCount >= total { break }
            from = receipt.entryCount
        }

        guard let last else { return outcome }
        if last.status == "active", let info = last.certificate {
            outcome.certificate = try saveCertificate(info.certificate, profile: profile, signer: signer)
        } else {
            outcome.suspendedMessage = last.statusMessage
                ?? "Участник приостановлен, новый сертификат не выдан. Обратитесь к оператору узла"
        }
        if let report = last.clearingReport, report.runId != current.knownClearingRunId {
            let hashes = Set(report.clearedTxHashes)
            let before = try journal.records().filter { $0.status == .cleared }.count
            try journal.markCleared(txHashes: hashes)
            outcome.clearedCount = try journal.records().filter { $0.status == .cleared }.count - before
            outcome.newReport = report
            current.lastReport = report
        }
        current.lastSyncAt = now
        state.save(current)
        return outcome
    }
```
