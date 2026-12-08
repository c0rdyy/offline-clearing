"""B9: приостановка и снятие, пополнение резерва, срок сертификата (US-10, US-7, US-13)."""

from sqlalchemy import select

from app.db import models as m
from conftest import page_csrf
from helpers import registered_device, signed_post


def card_url(device):
    return f"/admin/participants/{device.participant_id}"


def post(client, url, page, **data):
    return client.post(url, data={"csrf_token": page_csrf(client, page), **data}, follow_redirects=False)


def test_suspend_and_resume(app, admin_client, clock, db):
    a = registered_device(app, admin_client, "A")
    url = card_url(a)
    assert post(admin_client, f"{url}/suspend", url, reason="Утеря устройства").status_code == 303
    db.expire_all()
    participant = db.get(m.Participant, a.participant_id)
    assert participant.status == m.ParticipantStatus.suspended
    assert participant.status_reason == "Утеря устройства"
    assert "приостановлен" in admin_client.get(url).text

    body = a.sync(admin_client).json()
    assert body["status"] == "suspended" and body["certificate"] is None

    assert post(admin_client, f"{url}/resume", url).status_code == 303
    db.expire_all()
    assert db.get(m.Participant, a.participant_id).status == m.ParticipantStatus.active
    assert a.sync(admin_client).json()["certificate"] is not None

    actions = [x.action for x in db.scalars(select(m.AdminAuditLog).order_by(m.AdminAuditLog.id))]
    assert "participant_suspended" in actions and "participant_resumed" in actions


def test_cannot_suspend_twice_or_resume_active(app, admin_client, clock):
    a = registered_device(app, admin_client, "A")
    url = card_url(a)
    assert post(admin_client, f"{url}/resume", url).status_code == 400
    post(admin_client, f"{url}/suspend", url)
    assert post(admin_client, f"{url}/suspend", url).status_code == 400


def top_up(client, device, amount, key=None):
    return signed_post(client, "/api/v1/reserve/top-up",
                       {"participant_id": str(device.participant_id), "amount": amount}, key or device.key)


def test_top_up_increases_cap(app, client, clock, db):
    a = registered_device(app, client, "A", deposit=100_000, reserve=50_000)
    response = top_up(client, a, 20_000)
    assert response.status_code == 200, response.text
    body = response.json()
    assert (body["balance"], body["reserved"]) == (30_000, 70_000)
    assert body["certificate"]["spend_cap"] == 70_000
    last = db.scalars(select(m.LedgerEntry).order_by(m.LedgerEntry.id.desc())).first()
    assert (last.kind, last.amount, last.balance_after, last.reserved_after) == (m.LedgerKind.reserve, 20_000, 30_000, 70_000)


def test_top_up_insufficient_funds(app, client, clock):
    a = registered_device(app, client, "A", deposit=100_000, reserve=90_000)
    response = top_up(client, a, 10_001)
    assert response.status_code == 409
    assert response.json()["code"] == "insufficient_funds"


def test_top_up_refused_when_suspended(app, client, clock, db):
    a = registered_device(app, client, "A")
    db.get(m.Participant, a.participant_id).status = m.ParticipantStatus.suspended
    db.commit()
    response = top_up(client, a, 1_000)
    assert response.status_code == 403
    assert response.json()["code"] == "suspended"


def test_top_up_requires_own_signature(app, client, clock):
    a, b = registered_device(app, client, "A"), registered_device(app, client, "B")
    assert top_up(client, a, 1_000, key=b.key).status_code == 401


def test_cert_validity_setting(app, admin_client, clock, db):
    response = post(admin_client, "/admin/settings", "/admin/settings", cert_validity_days="3")
    assert response.status_code == 303
    assert admin_client.get("/api/v1/node").json()["cert_validity_days"] == 3
    a = registered_device(app, admin_client, "A")
    assert a.cert.valid_until - a.cert.valid_from == 3 * 86400
    audit = db.scalars(select(m.AdminAuditLog).where(m.AdminAuditLog.action == "settings_changed")).one()
    assert (audit.details["old"], audit.details["new"]) == (7, 3)


def test_cert_validity_bounds(admin_client, clock):
    for bad in ("0", "91", "семь"):
        assert post(admin_client, "/admin/settings", "/admin/settings", cert_validity_days=bad).status_code == 400
