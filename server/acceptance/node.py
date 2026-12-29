"""Работа с запущенным узлом по сети от имени участника и администратора.

Нужны только стандартная библиотека и пакет protocol, поэтому скрипты можно запускать
и против uvicorn, и против узла в docker compose. Для HTTPS сертификат узла проверяется
по файлу deploy/secrets/ca.crt.
"""

from __future__ import annotations

import base64
import html
import http.cookiejar
import json
import re
import ssl
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass, field

from protocol import crypto
from protocol.formats import Certificate, JournalEntry, PayeeCode, Transaction, TransactionCode
from protocol.payment import create_payment
from protocol.verify import ReceiverJournal, verify_incoming


@dataclass
class Response:
    status: int
    body: bytes
    elapsed: float
    headers: dict = field(default_factory=dict)

    def json(self):
        return json.loads(self.body)

    @property
    def text(self) -> str:
        return self.body.decode()


class Http:
    """Простой HTTP-клиент, который сохраняет cookie."""

    def __init__(self, base_url: str, cafile: str | None = None):
        self.base_url = base_url.rstrip("/")
        handlers: list = [urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()), _NoRedirect()]
        if self.base_url.startswith("https"):
            handlers.append(urllib.request.HTTPSHandler(context=ssl.create_default_context(cafile=cafile)))
        # Узел находится в локальной сети, системный прокси только помешал бы.
        handlers.append(urllib.request.ProxyHandler({}))
        self.opener = urllib.request.build_opener(*handlers)

    def request(self, method: str, path: str, body: bytes | None = None, headers: dict | None = None) -> Response:
        req = urllib.request.Request(self.base_url + path, data=body, method=method, headers=headers or {})
        start = time.perf_counter()
        try:
            with self.opener.open(req, timeout=120) as resp:
                data, status, headers = resp.read(), resp.status, dict(resp.headers)
        except urllib.error.HTTPError as exc:
            data, status, headers = exc.read(), exc.code, dict(exc.headers)
        return Response(status, data, time.perf_counter() - start, headers)

    def get(self, path: str) -> Response:
        return self.request("GET", path)

    def post_json(self, path: str, payload: dict | None = None, headers: dict | None = None) -> Response:
        body = json.dumps(payload or {}).encode()
        return self.request("POST", path, body, {"Content-Type": "application/json", **(headers or {})})

    def post_form(self, path: str, fields: dict) -> Response:
        body = urllib.parse.urlencode(fields).encode()
        return self.request("POST", path, body, {"Content-Type": "application/x-www-form-urlencoded"})


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Отключает автоматический переход, чтобы видеть код ответа 303."""

    def redirect_request(self, *args, **kwargs):
        return None


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


# --- Администратор -----------------------------------------------------------

@dataclass
class AccountRow:
    """Счет участника со страницы администратора."""

    participant_id: uuid.UUID
    name: str
    status: str
    balance: int
    reserved: int
    cleared_paid: int
    debt: int


def parse_money(text: str) -> int:
    """Переводит сумму со страницы в копейки."""
    text = html.unescape(text).strip()
    if text in ("—", ""):
        return 0
    sign = -1 if text.startswith("−") else 1
    digits = re.sub(r"[^\d,]", "", text)
    rub, _, kop = digits.partition(",")
    return sign * (int(rub or 0) * 100 + int((kop or "0").ljust(2, "0")[:2]))


def _cells(row_html: str) -> list[str]:
    return [re.sub(r"<[^>]+>", "", c).strip() for c in re.findall(r"<td[^>]*>(.*?)</td>", row_html, re.S)]


class Admin:
    """Работает с веб-интерфейсом администратора, как это делает человек в браузере."""

    def __init__(self, http_client: Http, login: str, password: str):
        self.http = http_client
        page = self.http.get("/admin/login")
        token = re.search(r'name="csrf_token" value="([^"]+)"', page.text).group(1)
        resp = self.http.post_form("/admin/login", {"login": login, "password": password, "csrf_token": token})
        if resp.status != 303:
            raise RuntimeError(f"вход администратора не выполнен: HTTP {resp.status}")
        self.csrf = re.search(r'name="csrf_token" value="([^"]+)"', self.http.get("/admin/participants").text).group(1)

    def create_participant(self, name: str, deposit_kopecks: int) -> tuple[uuid.UUID, str]:
        rub = f"{deposit_kopecks // 100},{deposit_kopecks % 100:02d}"
        resp = self.http.post_form("/admin/participants", {"name": name, "initial_deposit": rub, "csrf_token": self.csrf})
        if resp.status != 200:
            raise RuntimeError(f"участник не создан: HTTP {resp.status}")
        code = re.search(r'<p class="code">([^<]+)</p>', resp.text).group(1).strip()
        pid = re.search(r'href="/admin/participants/([0-9a-f-]{36})"', resp.text).group(1)
        return uuid.UUID(pid), code

    def accounts(self) -> dict[uuid.UUID, AccountRow]:
        page = self.http.get("/admin/participants").text
        rows = {}
        for row in re.findall(r"<tr>(.*?)</tr>", page, re.S):
            m = re.search(r'href="/admin/participants/([0-9a-f-]{36})"', row)
            if not m:
                continue
            c = _cells(row)
            pid = uuid.UUID(m.group(1))
            rows[pid] = AccountRow(pid, html.unescape(c[0]), c[2], parse_money(c[3]), parse_money(c[4]),
                                   parse_money(c[5]), parse_money(c[6]))
        return rows

    def run_clearing(self) -> tuple[int, str]:
        resp = self.http.post_form("/admin/clearing", {"csrf_token": self.csrf})
        if resp.status != 303:
            raise RuntimeError(f"клиринг не запущен: HTTP {resp.status} {resp.text[:300]}")
        location = resp.headers["location"] if "location" in resp.headers else resp.headers["Location"]
        run_id = int(location.rsplit("/", 1)[1])
        return run_id, self.http.get(location).text

    def violations_page(self) -> str:
        return self.http.get("/admin/violations").text

    def suspend(self, participant_id: uuid.UUID) -> None:
        self.http.post_form(f"/admin/participants/{participant_id}/suspend", {"csrf_token": self.csrf})


# --- Устройство участника ------------------------------------------------------

@dataclass(eq=False)
class Device:
    """Устройство участника без интерфейса.

    Повторяет поведение приложения: хранит ключ, сертификат и журнал, платит, принимает платежи
    и синхронизируется. Чтобы изобразить нарушителя, скрипты изменяют журнал напрямую.
    """

    name: str
    node: Http
    key: object = field(default_factory=crypto.generate_private_key)
    participant_id: uuid.UUID | None = None
    cert: Certificate | None = None
    certs: dict[int, Certificate] = field(default_factory=dict)
    node_public_key: bytes | None = None
    sent: list[Transaction] = field(default_factory=list)
    journal: list[JournalEntry] = field(default_factory=list)
    receiver: ReceiverJournal = field(default_factory=ReceiverJournal)
    synced_up_to: int = -1
    known_clearing_run_id: int | None = None
    sync_key: object | None = None

    def signed_post(self, path: str, payload: dict, *, tamper=None, key=None, key_kind: str | None = None,
                    prove_sync_key=None) -> Response:
        """Отправляет подписанный запрос. По умолчанию подписывает ключом платежей.

        key и key_kind задают другой ключ и заголовок X-Key, prove_sync_key добавляет подпись
        ключом синхронизации. Функция tamper изменяет тело уже после подписи.
        """
        challenge = self.node.post_json("/api/v1/challenges").json()
        body = json.dumps(payload).encode()
        nonce = base64.b64decode(challenge["nonce"])
        message = nonce + crypto.sha256(body)
        signature = crypto.sign(key or self.key, message)
        if tamper:
            body = tamper(body)
        headers = {"X-Challenge-Id": challenge["challenge_id"], "X-Signature": b64(signature),
                   "Content-Type": "application/json"}
        if key_kind:
            headers["X-Key"] = key_kind
        if prove_sync_key is not None:
            headers["X-Sync-Signature"] = b64(crypto.sign(prove_sync_key, message))
        return self.node.request("POST", path, body, headers)

    def enable_sync_key(self, sync_key=None) -> Response:
        """Создает ключ синхронизации и привязывает его на узле."""
        sync_key = sync_key or crypto.generate_private_key()
        resp = self.signed_post("/api/v1/participants/sync-key", {
            "participant_id": str(self.participant_id),
            "sync_public_key": b64(crypto.public_key_bytes(sync_key))}, prove_sync_key=sync_key)
        if resp.status == 200:
            self.sync_key = sync_key
        return resp

    def top_up(self, amount: int, *, key=None, key_kind: str | None = None) -> Response:
        resp = self.signed_post("/api/v1/reserve/top-up", {"participant_id": str(self.participant_id), "amount": amount},
                                key=key, key_kind=key_kind)
        if resp.status == 200:
            self._take_cert(resp.json()["certificate"])
        return resp

    def _take_cert(self, info: dict) -> None:
        self.cert = Certificate.from_bytes(base64.b64decode(info["certificate"]))
        self.certs[self.cert.serial] = self.cert

    def register(self, code: str, reserve: int) -> Response:
        resp = self.signed_post("/api/v1/participants/register", {
            "registration_code": code, "public_key": b64(crypto.public_key_bytes(self.key)), "reserve_amount": reserve})
        if resp.status == 200:
            body = resp.json()
            self.participant_id = uuid.UUID(body["participant_id"])
            self._take_cert(body["certificate"])
            self.node_public_key = base64.b64decode(body["node_public_key"])
        return resp

    @property
    def payee_qr(self) -> str:
        return PayeeCode(self.participant_id, self.name[:32]).to_qr()

    # --- Без сети ------------------------------------------------------------

    def pay(self, payee_qr: str, amount: int, now: int | None = None) -> str:
        """Создает платеж, записывает его в журнал и возвращает QR-код."""
        now = now or int(time.time())
        payee = PayeeCode.from_qr(payee_qr)
        tx = create_payment(self.key, self.cert, self.sent[-1] if self.sent else None,
                            payee_id=payee.payee_id, amount=amount, now=now)
        self.sent.append(tx)
        self.record("out", tx.to_bytes(), now)
        return TransactionCode(tx, self.cert).to_qr()

    def accept(self, qr: str, now: int | None = None) -> Transaction:
        """Проверяет платеж и записывает его в журнал."""
        now = now or int(time.time())
        code = verify_incoming(qr, node_public_key=self.node_public_key, own_id=self.participant_id,
                               now=now, journal=self.receiver)
        self.record("in", code.transaction.to_bytes(), now, code.certificate.to_bytes())
        self.receiver.record(code.transaction)
        return code.transaction

    def record(self, direction: str, tx_raw: bytes, now: int, payer_cert: bytes | None = None) -> JournalEntry:
        entry = JournalEntry.append(self.journal[-1] if self.journal else None, direction, tx_raw, now, payer_cert)
        self.journal.append(entry)
        return entry

    # --- Синхронизация -------------------------------------------------------

    def sync(self, entries: list[JournalEntry] | None = None, from_index: int | None = None) -> Response:
        """Отправляет один пакет записей. По умолчанию это первые неподтвержденные."""
        start = self.synced_up_to + 1 if from_index is None else from_index
        batch = self.journal[start:start + 500] if entries is None else entries
        payload = {"participant_id": str(self.participant_id), "from_index": start,
                   "entries": [entry_json(e) for e in batch]}
        if self.known_clearing_run_id is not None:
            payload["known_clearing_run_id"] = self.known_clearing_run_id
        resp = self.signed_post("/api/v1/sync", payload)
        if resp.status == 200:
            body = resp.json()
            if body["receipt"]["accepted_up_to_index"] is not None:
                self.synced_up_to = body["receipt"]["accepted_up_to_index"]
            if body.get("certificate"):
                self._take_cert(body["certificate"])
            report = body.get("clearing_report")
            if report:
                self.known_clearing_run_id = report["run_id"]
        return resp

    def sync_all(self) -> list[Response]:
        """Отправляет все неподтвержденные записи."""
        responses = []
        while True:
            resp = self.sync()
            responses.append(resp)
            if resp.status != 200 or self.synced_up_to >= len(self.journal) - 1:
                return responses


def entry_json(entry: JournalEntry) -> dict:
    data = {"index": entry.index, "direction": entry.direction, "tx": b64(entry.tx),
            "entry_hash": b64(entry.entry_hash), "recorded_at": entry.recorded_at}
    if entry.payer_certificate:
        data["payer_certificate"] = b64(entry.payer_certificate)
    return data


def rebuild_journal(records: list[tuple[str, bytes, int, bytes | None]]) -> list[JournalEntry]:
    """Собирает журнал заново с правильными хешами, как сделал бы нарушитель."""
    journal: list[JournalEntry] = []
    for direction, raw, at, cert in records:
        journal.append(JournalEntry.append(journal[-1] if journal else None, direction, raw, at, cert))
    return journal
