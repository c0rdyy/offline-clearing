"""Замер: прием и проверка журнала из 1000 транзакций (06_Требования_MVP.md, п. 3.4, ≤ 10 с).

    BENCH_DATABASE_URL=postgresql+psycopg://.../clearing_bench python server/perf/bench_sync.py

Плательщик оформляет 1000 платежей, его журнал передается через REST API
пакетами по 500 записей, как это делает клиент: с проверкой подписи запроса,
цепочки журнала, сертификатов и подписей всех транзакций, сохранением и
поиском нарушений. Затем получатель присылает те же 1000 транзакций входящими
(все дубликаты).
"""

from __future__ import annotations

import base64
import json
import time

from common import bench_url, fresh_database, timer

N = 1000


def main() -> None:
    url = bench_url()
    fresh_database(url)

    from fastapi.testclient import TestClient

    from app.config import Settings
    from app.main import create_app
    from protocol import crypto
    from protocol.formats import Certificate, JournalEntry
    from protocol.payment import create_payment
    from app.services import participants

    settings = Settings(database_url=url, node_key=crypto.generate_private_key(), jwt_secret=b"x" * 32)
    app = create_app(settings)
    client = TestClient(app, base_url="https://bench")

    def register(name):
        with app.state.session_factory() as db:
            created = participants.create_participant(db, None, name, 10**12)
        key = crypto.generate_private_key()
        body = json.dumps({"registration_code": created.registration_code,
                           "public_key": base64.b64encode(crypto.public_key_bytes(key)).decode(),
                           "reserve_amount": 10**11}).encode()
        r = post(client, "/api/v1/participants/register", body, key)
        cert = Certificate.from_bytes(base64.b64decode(r.json()["certificate"]["certificate"]))
        return key, cert

    payer_key, payer_cert = register("Плательщик")
    payee_key, payee_cert = register("Получатель")

    now = int(time.time())
    txs, out_journal, in_journal = [], [], []
    for _ in range(N):
        tx = create_payment(payer_key, payer_cert, txs[-1] if txs else None,
                            payee_id=payee_cert.participant_id, amount=100, now=now)
        txs.append(tx)
        out_journal.append(JournalEntry.append(out_journal[-1] if out_journal else None, "out", tx.to_bytes(), now))
        in_journal.append(JournalEntry.append(in_journal[-1] if in_journal else None, "in", tx.to_bytes(), now,
                                              payer_cert.to_bytes()))

    results: dict[str, float] = {}
    with timer(results, f"Плательщик: {N} исходящих, новые транзакции"):
        sync_all(client, payer_key, payer_cert.participant_id, out_journal)
    with timer(results, f"Получатель: {N} входящих, все дубликаты"):
        sync_all(client, payee_key, payee_cert.participant_id, in_journal)

    for name, seconds in results.items():
        verdict = "выполнено" if seconds <= 10 else "НЕ выполнено"
        print(f"{name}: {seconds:.2f} с (требование ≤ 10 с: {verdict})")


def post(client, path, body, key):
    from protocol import crypto

    challenge = client.post("/api/v1/challenges").json()
    nonce = base64.b64decode(challenge["nonce"])
    signature = crypto.sign(key, nonce + crypto.sha256(body))
    response = client.post(path, content=body, headers={
        "X-Challenge-Id": challenge["challenge_id"], "X-Signature": base64.b64encode(signature).decode(),
        "Content-Type": "application/json"})
    assert response.status_code == 200, response.text
    return response


def sync_all(client, key, participant_id, journal, batch=500):
    for start in range(0, len(journal), batch):
        entries = [{
            "index": e.index, "direction": e.direction, "tx": base64.b64encode(e.tx).decode(),
            "entry_hash": base64.b64encode(e.entry_hash).decode(), "recorded_at": e.recorded_at,
            **({"payer_certificate": base64.b64encode(e.payer_certificate).decode()} if e.payer_certificate else {}),
        } for e in journal[start:start + batch]]
        body = json.dumps({"participant_id": str(participant_id), "from_index": start, "entries": entries}).encode()
        result = post(client, "/api/v1/sync", body, key).json()
        assert not result["rejected"], result["rejected"][:3]


if __name__ == "__main__":
    main()
