"""Ticket feedback ("I got a ticket", added 2026-12-15).

Contract: camera + date/time + type ONLY. Extra fields are rejected
(no personal data can be stored), reports dedupe on
camera+type+minute, a per-IP hourly throttle applies, and the
aggregate endpoint returns calibration counts (by camera / local
hour / type). Each test uses a unique camera id + client IP so the
shared session DB and in-memory throttle stay isolated.
"""

from __future__ import annotations

import uuid
from datetime import datetime, timedelta, timezone

CHICAGO = timezone(timedelta(hours=-6))


def _camera() -> str:
    return "tf" + uuid.uuid4().hex[:10]


def _ip() -> dict:
    return {"X-Forwarded-For": f"203.0.113.{uuid.uuid4().int % 250 + 1}-"
                               f"{uuid.uuid4().hex[:6]}"}


def _occurred(hours_ago: float = 2, minute: int = 30) -> str:
    dt = (datetime.now(CHICAGO) - timedelta(hours=hours_ago)).replace(
        minute=minute, second=0, microsecond=0)
    return dt.isoformat()


def _post(client, camera, occurred=None, ticket_type="red_light",
          headers=None, **extra):
    body = {"camera_id": camera,
            "occurred_at": occurred or _occurred(),
            "ticket_type": ticket_type}
    body.update(extra)
    return client.post("/ticket_feedback", json=body,
                       headers=headers or _ip())


def test_create_report_201_no_personal_fields(client):
    camera = _camera()
    r = _post(client, camera)
    assert r.status_code == 201
    body = r.json()
    assert body["camera_id"] == camera
    assert body["ticket_type"] == "red_light"
    assert body["deduped"] is False
    assert body["known_camera"] is False  # synthetic id, not profiled
    # Nothing identity-shaped in the response.
    for forbidden in ("user_id", "device_id", "ip", "name", "plate"):
        assert forbidden not in body


def test_known_camera_flagged(client):
    r = _post(client, "1413", occurred=_occurred(hours_ago=5, minute=17))
    assert r.status_code in (200, 201)  # may dedupe vs a prior run
    assert r.json()["known_camera"] is True


def test_extra_personal_field_rejected_400(client):
    r = _post(client, _camera(), name="Some Driver", plate="ABC123")
    assert r.status_code == 400
    assert r.json()["error"] == "invalid_parameters"
    assert "no personal data" in r.json()["message"]


def test_validation_errors(client):
    camera = _camera()
    # Bad type.
    assert _post(client, camera, ticket_type="parking").status_code == 400
    # Missing camera.
    r = client.post("/ticket_feedback",
                    json={"occurred_at": _occurred(),
                          "ticket_type": "speed"}, headers=_ip())
    assert r.status_code == 400
    # Garbage camera id.
    assert _post(client, "not a camera!!").status_code == 400
    # Naive timestamp (no offset) — local hour would be ambiguous.
    naive = datetime.now().replace(second=0, microsecond=0).isoformat()
    assert _post(client, camera, occurred=naive).status_code == 400
    # Future.
    future = (datetime.now(CHICAGO) + timedelta(days=1)).isoformat()
    assert _post(client, camera, occurred=future).status_code == 400
    # Older than two years.
    ancient = (datetime.now(CHICAGO) - timedelta(days=800)).isoformat()
    assert _post(client, camera, occurred=ancient).status_code == 400
    # Unparseable.
    assert _post(client, camera, occurred="last tuesday").status_code == 400


def test_dedupe_same_camera_type_minute(client):
    camera = _camera()
    occurred = _occurred(hours_ago=3, minute=41)
    first = _post(client, camera, occurred=occurred)
    assert first.status_code == 201
    # Same minute, different seconds + different client: still one.
    same_minute = occurred.replace(":41:00", ":41:45")
    second = _post(client, camera, occurred=same_minute)
    assert second.status_code == 200
    assert second.json()["deduped"] is True
    assert second.json()["id"] == first.json()["id"]
    # Different type at the same minute is a different report.
    third = _post(client, camera, occurred=occurred, ticket_type="speed")
    assert third.status_code == 201


def test_per_ip_throttle_429(client, monkeypatch):
    monkeypatch.setenv("REDUNATOR_TICKET_FEEDBACK_PER_HOUR", "3")
    headers = _ip()
    for i in range(3):
        r = _post(client, _camera(), occurred=_occurred(hours_ago=1 + i),
                  headers=headers)
        assert r.status_code == 201
    r = _post(client, _camera(), occurred=_occurred(hours_ago=9),
              headers=headers)
    assert r.status_code == 429
    assert r.json()["error"] == "rate_limited"
    assert int(r.headers["retry-after"]) > 0
    # A different client is unaffected.
    r = _post(client, _camera(), occurred=_occurred(hours_ago=9))
    assert r.status_code == 201


def test_aggregate_counts_by_camera_hour_type(client):
    camera = _camera()
    # Two red-light reports in the same local hour, one speed later.
    base = (datetime.now(CHICAGO) - timedelta(days=1)).replace(
        hour=14, minute=5, second=0, microsecond=0)
    assert _post(client, camera, occurred=base.isoformat()
                 ).status_code == 201
    assert _post(client, camera,
                 occurred=base.replace(minute=50).isoformat()
                 ).status_code == 201
    assert _post(client, camera,
                 occurred=base.replace(hour=22).isoformat(),
                 ticket_type="speed").status_code == 201

    r = client.get("/ticket_feedback/aggregate",
                   params={"camera_id": camera})
    assert r.status_code == 200
    body = r.json()
    assert body["total"] == 3
    assert body["by_camera"] == [{"camera_id": camera, "count": 3}]
    # Local hour as reported (14:xx Chicago), not UTC.
    assert {h["hour"]: h["count"] for h in body["by_hour"]} == {14: 2, 22: 1}
    assert {t["ticket_type"]: t["count"]
            for t in body["by_type"]} == {"red_light": 2, "speed": 1}

    # Type filter narrows everything.
    r = client.get("/ticket_feedback/aggregate",
                   params={"camera_id": camera, "ticket_type": "speed"})
    assert r.json()["total"] == 1

    # Time window filter.
    since = base.replace(hour=20).isoformat()
    r = client.get("/ticket_feedback/aggregate",
                   params={"camera_id": camera, "since": since})
    assert r.json()["total"] == 1

    # Bad filter values are 400, not 500.
    assert client.get("/ticket_feedback/aggregate",
                      params={"ticket_type": "parking"}
                      ).status_code == 400
    assert client.get("/ticket_feedback/aggregate",
                      params={"since": "whenever"}).status_code == 400


def test_enforcement_flag_gates_ticket_feedback(client, monkeypatch):
    """Open while the flag is off (default); token-required once
    Gabriel flips it — same rollout as the other public endpoints."""
    monkeypatch.delenv("REDUNATOR_AUTH_ENFORCEMENT", raising=False)
    assert _post(client, _camera()).status_code == 201

    monkeypatch.setenv("REDUNATOR_AUTH_ENFORCEMENT", "1")
    assert _post(client, _camera()).status_code == 401
    assert client.get("/ticket_feedback/aggregate").status_code == 401
