"""Optional-rollout auth enforcement flag + POST /auth/refresh
(added 2026-12-15).

Contract under test (docs/auth-rollout.md):
* REDUNATOR_AUTH_ENFORCEMENT unset/off (the default): public data
  endpoints stay open — no token, expired token, and bad token all
  pass, so deploying this code cannot break the installed app.
* Flag on: those endpoints require a valid device JWT (401 missing /
  expired / mis-signed), while /health, /app/latest and /auth/device
  stay reachable so a device can always mint a token.
* Identity endpoints (/user_*) require a token regardless of the
  flag (shipped 2026-11-18; covered in test_auth.py, re-asserted
  here with the flag explicitly off).
* POST /auth/refresh exchanges a valid token for a fresh one with
  the same sub; expired/bad/missing -> 401; secret unset -> 503.
"""

from __future__ import annotations

from datetime import datetime, timedelta, timezone

import jwt
import pytest

from backend.auth import ENFORCED_PATHS, TOKEN_TTL_SECONDS, enforcement_enabled
from backend.tests.conftest import TEST_JWT_SECRET

PREDICT_BODY = {"camera_id": "1413", "timestamp": "2026-10-15T12:00:00"}


def _mint(device_id, secret=TEST_JWT_SECRET, **claims):
    now = datetime.now(timezone.utc)
    payload = {"sub": device_id, "iss": "redunator", "iat": now,
               "exp": now + timedelta(seconds=TOKEN_TTL_SECONDS)}
    payload.update(claims)
    return jwt.encode(payload, secret, algorithm="HS256")


@pytest.fixture()
def enforcement_on(monkeypatch):
    monkeypatch.setenv("REDUNATOR_AUTH_ENFORCEMENT", "1")


@pytest.fixture()
def enforcement_off(monkeypatch):
    monkeypatch.delenv("REDUNATOR_AUTH_ENFORCEMENT", raising=False)


# ---------------------------------------------------------------------------
# Flag parsing
# ---------------------------------------------------------------------------

def test_enforcement_default_off(monkeypatch):
    monkeypatch.delenv("REDUNATOR_AUTH_ENFORCEMENT", raising=False)
    assert enforcement_enabled() is False
    for value in ("", "0", "false", "no", "off", "anything-else"):
        monkeypatch.setenv("REDUNATOR_AUTH_ENFORCEMENT", value)
        assert enforcement_enabled() is False, value
    for value in ("1", "true", "TRUE", "yes", "on", " On "):
        monkeypatch.setenv("REDUNATOR_AUTH_ENFORCEMENT", value)
        assert enforcement_enabled() is True, value


def test_enforced_paths_are_the_public_data_endpoints():
    assert ENFORCED_PATHS == {
        "/predict_risk", "/predict_risk/batch", "/intersections",
        "/violation_trends", "/live/risk", "/live/conditions",
        "/live/cameras/status", "/live/cameras/reports",
        "/live/cameras/reports/aggregate",
        "/live/hourly_validation/prep",
        "/ticket_feedback", "/ticket_feedback/aggregate",
    }


# ---------------------------------------------------------------------------
# Flag OFF: public endpoints open, exactly as before the flip
# ---------------------------------------------------------------------------

def test_flag_off_predict_open_without_token(client, enforcement_off):
    r = client.post("/predict_risk", json=PREDICT_BODY)
    assert r.status_code == 200


def test_flag_off_bad_or_expired_token_still_passes(
        client, user_id, enforcement_off):
    """A stale cached token (e.g. after a secret rotation) must not
    break public endpoints while enforcement is off."""
    bad = _mint(user_id, secret="wrong-secret")
    expired = _mint(user_id, exp=datetime.now(timezone.utc)
                    - timedelta(seconds=1))
    for token in (bad, expired, "not-a-jwt"):
        r = client.get("/intersections", params={"limit": 1},
                       headers={"Authorization": f"Bearer {token}"})
        assert r.status_code == 200, token


def test_flag_off_user_endpoints_still_require_token(
        client, enforcement_off):
    r = client.get("/user_settings")
    assert r.status_code == 401


# ---------------------------------------------------------------------------
# Flag ON: public endpoints require a valid token
# ---------------------------------------------------------------------------

def test_flag_on_predict_requires_token(client, enforcement_on):
    r = client.post("/predict_risk", json=PREDICT_BODY)
    assert r.status_code == 401
    assert r.json()["error"] == "unauthorized"
    assert r.headers.get("www-authenticate") == "Bearer"


def test_flag_on_predict_accepts_valid_token(
        client, auth_headers, enforcement_on):
    r = client.post("/predict_risk", json=PREDICT_BODY,
                    headers=auth_headers)
    assert r.status_code == 200


def test_flag_on_expired_token_401(client, user_id, enforcement_on):
    expired = _mint(user_id, exp=datetime.now(timezone.utc)
                    - timedelta(seconds=1))
    r = client.get("/intersections", params={"limit": 1},
                   headers={"Authorization": f"Bearer {expired}"})
    assert r.status_code == 401
    assert "expired" in r.json()["message"]


def test_flag_on_bad_token_401(client, user_id, enforcement_on):
    bad = _mint(user_id, secret="wrong-secret")
    r = client.get("/intersections", params={"limit": 1},
                   headers={"Authorization": f"Bearer {bad}"})
    assert r.status_code == 401
    assert r.json()["error"] == "unauthorized"


def test_flag_on_malformed_header_401(client, enforcement_on):
    r = client.get("/intersections", params={"limit": 1},
                   headers={"Authorization": "Token abc"})
    assert r.status_code == 401


def test_flag_on_bootstrap_endpoints_stay_open(
        client, user_id, enforcement_on):
    """Health, update check, and token mint must work tokenless or
    no device could ever get a token after the flip."""
    assert client.get("/health").status_code == 200
    assert client.get("/app/latest").status_code == 200
    r = client.post("/auth/device", json={"device_id": user_id})
    assert r.status_code == 200
    # ...and the freshly minted token opens the gated endpoints.
    token = r.json()["access_token"]
    r = client.post("/predict_risk", json=PREDICT_BODY,
                    headers={"Authorization": f"Bearer {token}"})
    assert r.status_code == 200


def test_flag_on_without_secret_fails_closed(
        client, user_id, enforcement_on, monkeypatch):
    """Flip-order guard: enforcement on + secret unset = 401 for
    everyone (never silently open). Docs say set the secret first."""
    token = _mint(user_id)
    monkeypatch.delenv("REDUNATOR_JWT_SECRET", raising=False)
    r = client.get("/intersections", params={"limit": 1},
                   headers={"Authorization": f"Bearer {token}"})
    assert r.status_code == 401


def test_health_reports_auth_state(client, enforcement_on):
    body = client.get("/health").json()
    assert body["auth"] == {"enforcement_enabled": True,
                            "jwt_configured": True}


def test_health_reports_auth_state_off(client, enforcement_off):
    body = client.get("/health").json()
    assert body["auth"]["enforcement_enabled"] is False
    assert body["auth"]["jwt_configured"] is True


# ---------------------------------------------------------------------------
# POST /auth/refresh
# ---------------------------------------------------------------------------

def test_refresh_valid_token_same_sub(client, user_id, auth_headers):
    r = client.post("/auth/refresh", headers=auth_headers)
    assert r.status_code == 200
    body = r.json()
    assert body["token_type"] == "bearer"
    assert body["expires_in"] == TOKEN_TTL_SECONDS
    payload = jwt.decode(body["access_token"], TEST_JWT_SECRET,
                         algorithms=["HS256"], issuer="redunator")
    assert payload["sub"] == user_id
    # The refreshed token works on a protected endpoint.
    r = client.get("/user_settings", headers={
        "Authorization": f"Bearer {body['access_token']}"})
    assert r.status_code == 200


def test_refresh_missing_token_401(client):
    r = client.post("/auth/refresh")
    assert r.status_code == 401
    assert r.json()["error"] == "unauthorized"


def test_refresh_expired_token_401(client, user_id):
    expired = _mint(user_id, exp=datetime.now(timezone.utc)
                    - timedelta(seconds=1))
    r = client.post("/auth/refresh",
                    headers={"Authorization": f"Bearer {expired}"})
    assert r.status_code == 401
    assert "expired" in r.json()["message"]


def test_refresh_bad_token_401(client, user_id):
    bad = _mint(user_id, secret="wrong-secret")
    r = client.post("/auth/refresh",
                    headers={"Authorization": f"Bearer {bad}"})
    assert r.status_code == 401


def test_refresh_unset_secret_503(client, auth_headers, monkeypatch):
    monkeypatch.delenv("REDUNATOR_JWT_SECRET", raising=False)
    r = client.post("/auth/refresh", headers=auth_headers)
    assert r.status_code == 503
    assert r.json()["reason"] == "jwt_secret_not_configured"
