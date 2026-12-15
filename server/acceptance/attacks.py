"""Этап D3: пять атак из порядка приемки (02_Протокол.md, раздел 7) на собранной системе.

Шестая проверка (этап E2) относится к автосинхронизации: ключ синхронизации
без Face ID не подтверждает операции с деньгами (угроза У19, docs/10).

В отличие от protocol/tests/test_attacks.py, здесь атаки идут через сеть на запущенный
узел: регистрация, прием без сети с проверками получателя, синхронизация по REST API,
нарушения на странице администратора и исполнение в клиринге. Нарушитель моделируется
измененным приложением: он сам подписывает транзакции своим ключом и правит свой журнал.

    python -m acceptance.attacks --node http://127.0.0.1:8000 [--ca ca.crt] [--out d3.md]
"""

from __future__ import annotations

import argparse
import base64
import os
import sys
import time
import uuid
from dataclasses import replace

from protocol import crypto
from protocol.formats import Transaction, TransactionCode
from protocol.verify import CLOCK_SKEW, Rejected

from .node import Admin, Device, Http, b64, rebuild_journal
from .reconcile import manual_calculation, rub

RUB = 100


class Report:
    def __init__(self):
        self.rows: list[tuple[str, str, str, str, bool]] = []

    def check(self, attack: str, step: str, expected: str, actual: str, ok: bool) -> None:
        self.rows.append((attack, step, expected, actual, bool(ok)))
        print(f"[{'OK' if ok else 'FAIL'}] {attack}: {step} — {actual}", file=sys.stderr)

    @property
    def ok(self) -> bool:
        return all(r[4] for r in self.rows)

    def markdown(self) -> str:
        lines = ["| Атака | Действие нарушителя | Ожидается | Результат | Итог |", "|---|---|---|---|:---:|"]
        lines += [f"| {a} | {s} | {e} | {r} | {'выявлена / отклонена' if ok else '**НЕ ПРОЙДЕНО**'} |"
                  for a, s, e, r, ok in self.rows]
        return "\n".join(lines)


def rejected_code(fn) -> str:
    try:
        fn()
    except Rejected as exc:
        return f"отказ, проверка {exc.check}: {exc.code}"
    return "принят"


def resign(dev: Device, tx: Transaction, **changes) -> Transaction:
    forged = replace(tx, **changes)
    return forged.with_signature(crypto.sign(dev.key, forged.body()))


class Attacks:
    def __init__(self, node_url: str, ca: str | None, password: str, tag: str | None = None):
        self.http = Http(node_url, ca)
        self.admin = Admin(self.http, "admin", password)
        self.tag = time.strftime("%H%M%S") if tag is None else tag
        self.report = Report()

    def participant(self, name: str, deposit: int, reserve: int) -> Device:
        full = f"D3-{name}" + (f"-{self.tag}" if self.tag else "")
        _, code = self.admin.create_participant(full, deposit * RUB)
        dev = Device(full, self.http)
        resp = dev.register(code, reserve * RUB)
        assert resp.status == 200, resp.text
        return dev

    def violations_for(self, dev: Device) -> list[str]:
        page = self.admin.violations_page()
        cards = page.split('<div class="card" id="v')[1:]
        return [c for c in cards if f"/admin/participants/{dev.participant_id}" in c.split("</h2>")[0]]

    # 1 -------------------------------------------------------------------------
    def attack1_same_seq(self):
        """Пример из 04_Клиринг.md: резерв D 300 ₽, на счете 50 ₽, один номер двум получателям по 300 ₽."""
        name = "1. Повторное расходование: один seq двум получателям"
        self.admin.run_clearing()
        d = self.participant("D", 350, 300)
        e, f = self.participant("E", 0 + 1, 1), self.participant("F", 1, 1)
        qr_e = d.pay(e.payee_qr, 300 * RUB)
        d.sent.clear()  # откат состояния приложения: снова seq 1 и полный лимит
        qr_f = d.pay(f.payee_qr, 300 * RUB)
        te, tf = e.accept(qr_e), f.accept(qr_f)
        self.report.check(name, "Оплата 300 ₽ получателю E и 300 ₽ получателю F с seq = 1",
                          "без сети оба получателя принимают (выявить нельзя)",
                          f"E и F приняли, seq {te.seq} и {tf.seq}", te.seq == tf.seq == 1)

        before = self.admin.accounts()
        e.sync_all()
        resp = f.sync_all()[-1]
        cards = self.violations_for(d)
        status = self.admin.accounts()[d.participant_id].status
        self.report.check(name, "Синхронизация E, затем F", "нарушение double_spend, участник приостановлен",
                          f"нарушений у D: {len(cards)}, «повторное расходование» в карточке: "
                          f"{'да' if cards and 'повторное расходование' in cards[0].lower() else 'нет'}, статус D: {status}",
                          resp.status == 200 and len(cards) == 1 and "повторное расходование" in cards[0].lower()
                          and status == "приостановлен")
        both = cards and all(t.tx_hash.hex() in cards[0] for t in (te, tf))
        self.report.check(name, "Доказательства у администратора", "обе подписанные транзакции на странице нарушений",
                          f"хеши обеих транзакций на странице: {'да' if both else 'нет'}", both)

        resp = d.sync_all()[-1]
        body = resp.json()
        self.report.check(name, "Нарушитель D синхронизируется за новым сертификатом",
                          "сертификат не выдается, статус suspended",
                          f"HTTP {resp.status}, статус {body.get('status')}, сертификат: "
                          f"{'выдан' if body.get('certificate') else 'нет'}",
                          resp.status == 200 and body.get("status") == "suspended" and not body.get("certificate"))

        run_id, _ = self.admin.run_clearing()
        after = self.admin.accounts()
        exp = manual_calculation(before, [(d.participant_id, e.participant_id, 300 * RUB),
                                          (d.participant_id, f.participant_id, 300 * RUB)])[d.participant_id]
        a = after[d.participant_id]
        ok = (a.reserved, a.balance, a.debt) == (exp.reserved, exp.balance, exp.operator) \
            and after[e.participant_id].balance == 300 * RUB and after[f.participant_id].balance == 300 * RUB
        self.report.check(name, f"Клиринг № {run_id}", "E и F получают по 300 ₽: резерв D 300, счет D 50, "
                          "оператор 250 с задолженностью D",
                          f"резерв D {rub(a.reserved)}, счет D {rub(a.balance)}, задолженность {rub(a.debt)}; "
                          f"E +{rub(after[e.participant_id].balance)}, F +{rub(after[f.participant_id].balance)}", ok)

    def attack1_skip_seq(self):
        name = "1. Повторное расходование через пропуск номера"
        x = self.participant("X", 100, 100)
        b, c = self.participant("B", 1, 1), self.participant("C", 1, 1)
        t1 = b.accept(x.pay(b.payee_qr, 100 * RUB))
        x.sent.clear()
        x.pay(c.payee_qr, 100 * RUB)
        fresh = x.sent[-1]
        naive = resign(x, fresh, seq=3, prev_hash=t1.tx_hash)
        self.report.check(name, "seq = 3, cumulative = amount (прошлый платеж не учтен)",
                          "получатель отклоняет: при seq 3 cumulative ≥ amount + 2",
                          rejected_code(lambda: c.accept(TransactionCode(naive, x.cert).to_qr())),
                          True)
        sly = resign(x, fresh, seq=3, prev_hash=t1.tx_hash, amount=9_998, cumulative=10_000)
        accepted = c.accept(TransactionCode(sly, x.cert).to_qr())
        self.report.check(name, "seq = 3, amount 99,98 ₽, cumulative 100 ₽ (как будто seq 1–2 по 1 коп.)",
                          "без сети получатель принять может", f"C принял платеж {rub(accepted.amount)} ₽",
                          accepted.seq == 3)
        c.sync_all()
        b.sync_all()
        cards = self.violations_for(x)
        self.report.check(name, "Синхронизация C и B", "нарушение chain_break по seq 3",
                          f"нарушений у X: {len(cards)}, «разрыв цепочки»: "
                          f"{'да' if cards and 'разрыв цепочки' in cards[0].lower() else 'нет'}",
                          len(cards) == 1 and "разрыв цепочки" in cards[0].lower() and ", платеж № 3" in cards[0])

    # 2 -------------------------------------------------------------------------
    def attack2_change_amount_or_payee(self):
        name = "2. Изменение суммы или получателя"
        x = self.participant("Y", 1000, 1000)
        b, c = self.participant("G", 1, 1), self.participant("H", 1, 1)
        qr = x.pay(b.payee_qr, 10 * RUB)
        code = TransactionCode.from_qr(qr)
        tx = code.transaction
        more = replace(tx, amount=900 * RUB, cumulative=900 * RUB)
        self.report.check(name, "Получатель G меняет сумму 10 ₽ → 900 ₽ в QR-коде", "отказ: подпись не сходится",
                          rejected_code(lambda: b.accept(TransactionCode(more, code.certificate).to_qr())), True)
        other = replace(tx, payee_id=c.participant_id)
        self.report.check(name, "Код перенаправлен получателю H (payee_id заменен)", "отказ: подпись не сходится",
                          rejected_code(lambda: c.accept(TransactionCode(other, code.certificate).to_qr())), True)

        # Измененное приложение G пишет поддельную транзакцию в свой журнал и синхронизирует.
        b.record("in", more.to_bytes(), int(time.time()), code.certificate.to_bytes())
        body = b.sync_all()[-1].json()
        rej = [r["code"] for r in body["rejected"]]
        self.report.check(name, "G синхронизирует поддельную запись", "узел отклоняет запись, плательщика не обвиняет",
                          f"отклонено: {rej}, сохранено {body['stored']}, нарушений у Y: {len(self.violations_for(x))}",
                          rej == ["transaction_signature"] and body["stored"] == 0 and not self.violations_for(x))

    # 3 -------------------------------------------------------------------------
    def attack3_journal(self):
        name = "3. Изменение или удаление записи журнала"
        x = self.participant("Z", 1000, 1000)
        b, c = self.participant("J", 1, 1), self.participant("K", 1, 1)
        t1 = c.accept(x.pay(c.payee_qr, 10 * RUB))
        t2 = b.accept(x.pay(b.payee_qr, 700 * RUB))

        # Правка записи без пересчета цепочки entry_hash.
        tampered = list(x.journal)
        tampered[1] = replace(tampered[1], tx=resign(x, t2, amount=7 * RUB, cumulative=17 * RUB).to_bytes())
        resp = x.sync(entries=tampered, from_index=0)
        self.report.check(name, "Плательщик Z меняет сумму записи № 1 (700 ₽ → 7 ₽) без пересчета entry_hash",
                          "узел отклоняет пакет: цепочка записей нарушена",
                          f"HTTP {resp.status}, {resp.json().get('code')}: {resp.json().get('message')}",
                          resp.status == 409 and resp.json().get("code") == "journal_chain")

        resp = x.sync(entries=x.journal[1:], from_index=1)
        self.report.check(name, "Z удаляет запись № 0 и отправляет журнал с № 1", "узел отклоняет: пропуск записей",
                          f"HTTP {resp.status}, {resp.json().get('code')}: {resp.json().get('message')}",
                          resp.status == 409 and resp.json().get("code") == "sync_gap")

        # Журнал переписан целиком: t2 удален, цепочка entry_hash пересчитана, следующий платеж seq 3 от t1.
        t3 = resign(x, t1, seq=3, amount=10 * RUB, cumulative=20 * RUB + 1, prev_hash=t1.tx_hash,
                    tx_id=uuid.uuid4(), payee_id=c.participant_id)
        now = int(time.time())
        x.journal = rebuild_journal([("out", t1.to_bytes(), now, None), ("out", t3.to_bytes(), now, None)])
        body = x.sync_all()[-1].json()
        self.report.check(name, "Z переписывает журнал без платежа 700 ₽ с пересчетом entry_hash и синхронизирует",
                          "узел принимает журнал Z: сам по себе он согласован",
                          f"сохранено {body['stored']}, отклонено {len(body['rejected'])}",
                          body["stored"] == 2 and not body["rejected"])
        b.sync_all()
        cards = self.violations_for(x)
        self.report.check(name, "Получатель J синхронизирует скрытый платеж 700 ₽",
                          "платеж раскрыт, нарушение chain_break между seq 2 и 3",
                          f"нарушений у Z: {len(cards)}, «разрыв цепочки»: "
                          f"{'да' if cards and 'разрыв цепочки' in cards[0].lower() else 'нет'}, "
                          f"хеш скрытого платежа в доказательствах: {'да' if cards and t2.tx_hash.hex() in cards[0] else 'нет'}",
                          len(cards) == 1 and "разрыв цепочки" in cards[0].lower() and t2.tx_hash.hex() in cards[0])
        self.admin.run_clearing()
        acc = self.admin.accounts()
        self.report.check(name, "Клиринг", "скрытый платеж исполнен: J получает 700 ₽",
                          f"счет J {rub(acc[b.participant_id].balance)} (было 0,00)",
                          acc[b.participant_id].balance == 700 * RUB)

    # 4 -------------------------------------------------------------------------
    def attack4_replay(self):
        name = "4. Повторная передача принятой транзакции"
        self.admin.run_clearing()
        x = self.participant("P", 1000, 1000)
        b, c = self.participant("Q", 1, 1), self.participant("R", 1, 1)
        qr = x.pay(b.payee_qr, 50 * RUB)
        t1 = b.accept(qr)
        self.report.check(name, "Тот же QR-код повторно получателю Q", "отказ: платеж уже принят",
                          rejected_code(lambda: b.accept(qr)), True)
        self.report.check(name, "Тот же QR-код получателю R", "отказ: платеж адресован другому",
                          rejected_code(lambda: c.accept(qr)), True)

        before = self.admin.accounts()
        # Измененное приложение Q дважды записывает t1 в журнал, плательщик тоже синхронизирует t1.
        b.record("in", t1.to_bytes(), int(time.time()), x.cert.to_bytes())
        body_b = b.sync_all()[-1].json()
        body_x = x.sync_all()[-1].json()
        self.report.check(name, "Q присылает t1 дважды, P присылает t1 тоже",
                          "узел хранит одну транзакцию, остальное — дубликаты",
                          f"Q: сохранено {body_b['stored']}, дубликатов {body_b['duplicates']}; "
                          f"P: сохранено {body_x['stored']}, дубликатов {body_x['duplicates']}",
                          body_b["stored"] == 1 and body_x["stored"] == 0 and body_x["duplicates"] == 1)
        run_id, _ = self.admin.run_clearing()
        after = self.admin.accounts()
        gain = after[b.participant_id].balance - before[b.participant_id].balance
        self.report.check(name, f"Клиринг № {run_id}", "платеж исполнен один раз: Q +50 ₽",
                          f"Q +{rub(gain)}, резерв P {rub(after[x.participant_id].reserved)}",
                          gain == 50 * RUB and after[x.participant_id].reserved == 950 * RUB)

    # 5 -------------------------------------------------------------------------
    def attack5_expired(self):
        name = "5. Сертификат с истекшим сроком"
        x = self.participant("S", 1000, 1000)
        b = self.participant("T", 1, 1)
        cert = x.cert
        expired_at = cert.valid_until + CLOCK_SKEW + 60
        x.pay(b.payee_qr, 10 * RUB)
        honest_tx = x.sent[-1]
        qr = TransactionCode(honest_tx, cert).to_qr()
        self.report.check(name, "Платеж по сертификату предъявлен, когда срок истек по часам получателя",
                          "отказ: сертификат истек",
                          rejected_code(lambda: b.accept(qr, now=expired_at)), True)
        late = resign(x, honest_tx, created_at=expired_at, tx_id=uuid.uuid4())
        self.report.check(name, "Измененное приложение подписывает платеж после срока (created_at > valid_until)",
                          "отказ: сертификат истек",
                          rejected_code(lambda: b.accept(TransactionCode(late, cert).to_qr(), now=expired_at)), True)
        early = resign(x, honest_tx, created_at=cert.valid_from - CLOCK_SKEW - 3600, tx_id=uuid.uuid4())
        b.record("in", late.to_bytes(), int(time.time()), cert.to_bytes())
        b.record("in", early.to_bytes(), int(time.time()), cert.to_bytes())
        body = b.sync_all()[-1].json()
        codes = sorted(r["code"] for r in body["rejected"])
        self.report.check(name, "Измененное приложение получателя вносит такие платежи в журнал и синхронизирует",
                          "узел отклоняет обе записи: оформлены вне срока сертификата (после и до него)",
                          f"отклонено: {codes}, сохранено {body['stored']}",
                          codes == ["certificate_expired", "certificate_expired"] and body["stored"] == 0)

    # 6 -------------------------------------------------------------------------
    def attack6_sync_key(self):
        """У19 (docs/10): ключ синхронизации без Face ID не подтверждает операции с деньгами."""
        name = "6. Деньги по ключу синхронизации"
        x = self.participant("U", 1000, 100)
        resp = x.enable_sync_key()
        assert resp.status == 200, resp.text
        before = self.admin.accounts()[x.participant_id]

        resp = x.top_up(500 * RUB, key=x.sync_key, key_kind="sync")
        self.report.check(name, "Пополнение резерва подписано ключом синхронизации (X-Key: sync)",
                          "403 payment_key_required", f"{resp.status} {resp.json().get('code')}",
                          resp.status == 403 and resp.json().get("code") == "payment_key_required")
        resp = x.top_up(500 * RUB, key=x.sync_key, key_kind="payment")
        self.report.check(name, "Та же подпись ключом синхронизации выдана за подпись ключом платежей",
                          "401 bad_signature", f"{resp.status} {resp.json().get('code')}",
                          resp.status == 401 and resp.json().get("code") == "bad_signature")
        intruder = crypto.generate_private_key()
        resp = x.signed_post("/api/v1/participants/sync-key", {
            "participant_id": str(x.participant_id), "sync_public_key": b64(crypto.public_key_bytes(intruder))},
            key=x.sync_key, key_kind="sync", prove_sync_key=intruder)
        self.report.check(name, "Ключом синхронизации привязывается другой ключ синхронизации",
                          "403 payment_key_required", f"{resp.status} {resp.json().get('code')}",
                          resp.status == 403 and resp.json().get("code") == "payment_key_required")
        after = self.admin.accounts()[x.participant_id]
        self.report.check(name, "Счет и резерв после попыток", "без изменений",
                          f"счет {rub(after.balance)}, резерв {rub(after.reserved)}",
                          (after.balance, after.reserved) == (before.balance, before.reserved))
        resp = x.sync()
        self.report.check(name, "Синхронизация ключом платежей, как в MVP, после привязки ключа синхронизации",
                          "принята", f"{resp.status}", resp.status == 200)

    def run_all(self) -> Report:
        for attack in (self.attack1_same_seq, self.attack1_skip_seq, self.attack2_change_amount_or_payee,
                       self.attack3_journal, self.attack4_replay, self.attack5_expired, self.attack6_sync_key):
            attack()
        return self.report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m acceptance.attacks")
    parser.add_argument("--node", default="http://127.0.0.1:8000")
    parser.add_argument("--ca")
    parser.add_argument("--out")
    parser.add_argument("--tag", help="суффикс имен участников (по умолчанию время; пустая строка — без суффикса)")
    args = parser.parse_args(argv)
    report = Attacks(args.node, args.ca, os.environ.get("OC_ADMIN_PASSWORD") or input("Пароль администратора: "), args.tag).run_all()
    text = report.markdown() + f"\n\n**Итог D3: {'все атаки выявлены или отклонены' if report.ok else 'ЕСТЬ НЕПРОЙДЕННЫЕ ПРОВЕРКИ'}.**"
    print(text)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text + "\n")
    return 0 if report.ok else 1


if __name__ == "__main__":
    sys.exit(main())
