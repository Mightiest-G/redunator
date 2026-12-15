"""Speed-camera layer: GET /speed_cameras + camera_type fields.

Speed values are OBSERVED historical averages (hhkd-xvj4 via
build_speed_camera_profiles.py), not predictions, and speed bands
(LOW <10, MEDIUM 10-<50, HIGH >=50/day) are deliberately NOT the
red-light bands (LOW <4, HIGH >=10/day). These tests pin that
distinction so a future refactor cannot silently merge the scales.
"""
from __future__ import annotations

import pytest

from backend import config
from backend.routers.predict import speed_band, speed_risk_score


def test_speed_band_thresholds_are_not_red_light_bands():
    # 9/day is HIGH-adjacent for red-light (>=10) but LOW for speed.
    assert speed_band(9.99) == "LOW"
    assert speed_band(10.0) == "MEDIUM"
    assert speed_band(49.99) == "MEDIUM"
    assert speed_band(50.0) == "HIGH"
    assert config.SPEED_BAND_LOW_MAX != config.DAILY_BAND_LOW_MAX
    assert config.SPEED_BAND_HIGH_MIN != config.DAILY_BAND_HIGH_MIN


def test_speed_risk_score_scale():
    assert speed_risk_score(0) == 0.0
    assert speed_risk_score(75) == pytest.approx(0.5)
    assert speed_risk_score(10_000) == 1.0


def test_speed_cameras_list(client):
    r = client.get("/speed_cameras", params={"limit": 500})
    assert r.status_code == 200
    rows = r.json()
    # 212 cameras in the 2026-04-11..2026-10-07 build; a rebuild may
    # shift the count, so assert a sane floor, not the exact number.
    assert len(rows) >= 150
    assert all(row["camera_type"] == "speed" for row in rows)
    assert all(row["camera_id"].startswith("CHI") for row in rows)
    # Hottest first.
    avgs = [row["typical_daily"] for row in rows]
    assert avgs == sorted(avgs, reverse=True)
    top = rows[0]
    assert top["band"] == "HIGH"
    assert top["latitude"] is not None and top["longitude"] is not None
    assert "OBSERVED" in top["note"]
    assert "NOT comparable to red-light bands" in top["note"]
    assert top["window_start"] < top["window_end"]
    # School split present (CPS calendar) for the top camera.
    assert top["typical_school_day"] is not None
    assert top["typical_non_school_day"] is not None


def test_speed_cameras_filters(client):
    r = client.get("/speed_cameras", params={"band": "LOW", "limit": 500})
    assert r.status_code == 200
    assert all(row["typical_daily"] < config.SPEED_BAND_LOW_MAX
               for row in r.json())
    r = client.get("/speed_cameras", params={"q": "ASHLAND"})
    assert r.status_code == 200
    assert len(r.json()) >= 1
    assert all("ASHLAND" in row["address"] for row in r.json())
    r = client.get("/speed_cameras", params={"band": "EXTREME"})
    assert r.status_code == 400


def test_red_light_responses_carry_camera_type(client):
    r = client.get("/intersections", params={"limit": 5})
    assert r.status_code == 200
    assert all(row["camera_type"] == "red_light" for row in r.json())
    r = client.post("/predict_risk", json={
        "camera_id": "1413", "timestamp": "2026-10-15T12:00:00"})
    assert r.status_code == 200
    assert r.json()["camera_type"] == "red_light"
