"""B4: создание участника, код регистрации, зачисление, история и журнал действий (US-9, US-10, T-9)."""

import re

from sqlalchemy import select

from app.db.models import Account, AdminAuditLog, LedgerEntry, LedgerKind, Participant, ParticipantStatus
from app.services.participants import CODE_ALPHABET, hash_code
from conftest import page_csrf


def create(client, name="Алиса", deposit="1500,50"):
    return client.post("/admin/participants", data={"name": name, "initial_deposit": deposit, "csrf_token": page_csrf(client)})


def test_create_participant_with_code(admin_client, db, clock):
    response = create(admin_client)
    assert response.status_code == 200
    code = re.search(r'<p class="code">([A-Z0-9]{8})</p>', response.text).group(1)
    assert set(code) <= set(CODE_ALPHABET)

    participant = db.scalar(select(Participant))
    assert participant.name == "Алиса"
    assert participant.status == ParticipantStatus.pending
    assert participant.registration_code_hash == hash_code(code)  # хранится только хеш
    assert code.encode() not in participant.registration_code_hash
    assert (participant.registration_code_expires.timestamp() - clock.now) == 24 * 3600

    account = db.scalar(select(Account).where(Account.participant_id == participant.id))
    assert (account.balance, account.reserved, account.cleared_paid) == (150050, 0, 0)

    entry = db.scalar(select(LedgerEntry))
    assert (entry.kind, entry.amount, entry.balance_after, entry.reserved_after) == (LedgerKind.deposit, 150050, 150050, 0)
    assert entry.account_id == account.id

    audit = db.scalars(select(AdminAuditLog).where(AdminAuditLog.action == "participant_created")).one()
    assert audit.details["participant_id"] == str(participant.id)
    assert audit.details["initial_deposit"] == 150050
    assert code not in str(audit.details)


def test_list_and_card(admin_client, db):
    create(admin_client, name="Борис", deposit="100")
    participant = db.scalar(select(Participant))
    listing = admin_client.get("/admin/participants")
    assert "Борис" in listing.text and "Ожидает регистрации" in listing.text
    card = admin_client.get(f"/admin/participants/{participant.id}")
    assert card.status_code == 200
    assert "100\u00a0₽" in card.text and "Зачисление" in card.text


def test_deposit(admin_client, db):
    create(admin_client, deposit="0")
    participant = db.scalar(select(Participant))
    url = f"/admin/participants/{participant.id}"
    response = admin_client.post(f"{url}/deposit", data={"amount": "250,25", "csrf_token": page_csrf(admin_client, url)}, follow_redirects=False)
    assert response.status_code == 303
    db.expire_all()
    account = db.scalar(select(Account).where(Account.participant_id == participant.id))
    assert account.balance == 25025
    entries = db.scalars(select(LedgerEntry)).all()
    assert [(e.kind, e.amount, e.balance_after) for e in entries] == [(LedgerKind.deposit, 25025, 25025)]
    audit = db.scalars(select(AdminAuditLog).where(AdminAuditLog.action == "deposit")).one()
    assert audit.details["amount"] == 25025
    assert "сумма зачислена" in admin_client.get(f"{url}?notice=deposit").text.lower()


def test_deposit_rejects_bad_amount(admin_client, db):
    create(admin_client, deposit="0")
    participant = db.scalar(select(Participant))
    url = f"/admin/participants/{participant.id}"
    for bad in ("-5", "1,234", "abc", "0"):
        response = admin_client.post(f"{url}/deposit", data={"amount": bad, "csrf_token": page_csrf(admin_client, url)})
        assert response.status_code == 400, bad
    assert db.scalars(select(LedgerEntry)).all() == []


def test_create_rejects_long_name(admin_client, db):
    response = create(admin_client, name="Очень длинное имя участника")  # > 32 байт UTF-8
    assert response.status_code == 400
    assert db.scalar(select(Participant)) is None


def test_new_registration_code_replaces_old(admin_client, db):
    first = re.search(r'class="code">(\w+)<', create(admin_client).text).group(1)
    participant = db.scalar(select(Participant))
    url = f"/admin/participants/{participant.id}"
    response = admin_client.post(f"{url}/registration-code", data={"csrf_token": page_csrf(admin_client, url)})
    second = re.search(r'class="code">(\w+)<', response.text).group(1)
    db.expire_all()
    assert db.get(Participant, participant.id).registration_code_hash == hash_code(second)
    assert first != second


def test_actions_require_csrf(admin_client, db):
    response = admin_client.post("/admin/participants", data={"name": "X", "initial_deposit": "1", "csrf_token": "bad"})
    assert response.status_code == 403
    assert db.scalar(select(Participant)) is None


def test_audit_page(admin_client):
    create(admin_client)
    page = admin_client.get("/admin/audit").text
    assert "Создание участника" in page and "Начальный остаток 1\u202f500,50\u00a0₽" in page
    assert 'data-action="login"' in page and ">Алиса</a>" in page
