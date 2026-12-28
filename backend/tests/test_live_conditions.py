"""Live conditions / camera status / camera reports / hourly prep
(2026-12-28). Network providers are patched at the router namespace;
the TomTom client itself is unit-tested with a fake http_get, so no
test touches the network or needs a key.
"""

from __future__ import annotations

import sqlite3
import uuid
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

import pytest

import live_conditions as lc
from backend.routers import live_conditions as router_mod
from live_signals import LiveSignal

CHICAGO = ZoneInfo("America/Chicago")
LAT, LON = 41.8781, -87.6298


@pytest.fixture(autouse=True)
def _reset_state(monkeypatch):
    router_mod.reset_camera_status_state()
    router_mod.reset_report_throttle()
    lc.clear_tomtom_cache()
    monkeypatch.setenv("REDUNATOR_CAMERA_AUTO_REFRESH", "0")
    monkeypatch.setenv("REDUNATOR_CAMERA_REFRESH_MIN_INTERVAL_S", "0")
    yield
    router_mod.reset_camera_status_state()
    router_mod.reset_report_throttle()


def _signals(stale=False):
    now = datetime.now(timezone.utc)
    fetched = now - timedelta(hours=3) if stale else now
    return {
        "open-meteo-current": LiveSignal(
            source="open-meteo-current", fetched_at=fetched,
            as_of=fetched,
            values={"temperature_c": -2.0, "precipitation_mm": 0.0,
                    "wind_speed_kmh": 12.0, "weather_code": 1},
            stale=stale, error=None, max_age_seconds=3600),
        "open-meteo-forecast": LiveSignal(
            source="open-meteo-forecast", fetched_at=now, as_of=now,
            values={"hours": ["2026-12-28T13:00:00"],
                    "temperature_c": [-1.0],
                    "precipitation_probability_pct": [10],
                    "precipitation_mm": [0.0]},
            stale=False, error=None, max_age_seconds=6 * 3600),
    }


@pytest.fixture()
def fake_conditions(monkeypatch):
    monkeypatch.setattr(router_mod, "collect_live_signals",
                        lambda names=None: _signals())
    monkeypatch.setattr(
        router_mod, "tomtom_conditions",
        lambda lat, lon, radius, now=None: {
            "source": "tomtom", "status": "not_configured",
            "stale": True, "flow": None, "incidents": [],
            "construction": [], "incident_count": 0,
            "construction_count": 0})
    monkeypatch.setattr(
        router_mod, "alerts_summary",
        lambda: {"active_count": 1, "sample": [{"id": "1"}],
                 "note": "audit-only context; not applied to risk"})


# ---------------------------------------------------------------------------
# GET /live/conditions
# ---------------------------------------------------------------------------

def test_conditions_bundle_audit_only(client, fake_conditions):
    r = client.get("/live/conditions", params={
        "lat": LAT, "lon": LON, "at": "2026-12-28T13:00:00-06:00",
        "radius_m": 3000})
    assert r.status_code == 200
    body = r.json()
    assert body["adjustment_applied"] is False
    assert body["audit_only"] is True
    assert body["weather"]["current"]["temperature_c"] == -2.0
    assert body["weather"]["forecast_next_hours"]
    # No TomTom key in the test env shape: honest not_configured.
    assert body["traffic"]["status"] == "not_configured"
    assert body["traffic"]["construction"] == []
    for section in ("events", "closures", "cameras_nearby"):
        assert "stale" in body[section], section
        assert "fetched_at" in body[section], section
    # 2026-12-28 is CPS winter break: school zone inactive, park
    # zone typically active at 13:00.
    school = body["school_zone"]
    assert school["is_school_day"] is False
    assert school["school_break"] == "winter_break"
    assert school["school_zone"]["active"] is False
    assert school["park_zone"]["typically_active"] is True
    assert all(c["type"] == "speed"
               for c in school["nearby_speed_cameras"])
    assert body["cta_alerts"]["active_count"] == 1
    assert "approved" in body["camera_reports"]


def test_conditions_defaults_to_loop(client, fake_conditions):
    r = client.get("/live/conditions")
    assert r.status_code == 200
    assert r.json()["location"]["defaulted_to_loop"] is True


def test_conditions_stale_weather_dropped(client, monkeypatch,
                                          fake_conditions):
    monkeypatch.setattr(router_mod, "collect_live_signals",
                        lambda names=None: _signals(stale=True))
    r = client.get("/live/conditions", params={"lat": LAT, "lon": LON})
    assert r.status_code == 200
    weather = r.json()["weather"]
    assert weather["current"] is None  # stale values never served
    assert weather["signals"]["open-meteo-current"]["stale"] is True


@pytest.mark.parametrize("params", [
    {"lat": LAT},                       # half a point
    {"lat": 91, "lon": LON},
    {"lat": LAT, "lon": -181},
    {"lat": "x", "lon": LON},
    {"lat": LAT, "lon": LON, "radius_m": 50},
    {"lat": LAT, "lon": LON, "at": "2026-12-28T13:00:00"},  # naive
    {"lat": LAT, "lon": LON, "at": "whenever"},
])
def test_conditions_validation_400(client, params):
    r = client.get("/live/conditions", params=params)
    assert r.status_code == 400
    assert r.json()["error"] == "invalid_parameters"


# ---------------------------------------------------------------------------
# School-zone hours (pure logic + real CPS calendar)
# ---------------------------------------------------------------------------

@pytest.mark.parametrize("hhmm,active,children", [
    ((6, 59), False, False), ((7, 0), True, True),
    ((15, 59), True, True), ((16, 0), True, False),
    ((18, 59), True, False), ((19, 0), False, False),
])
def test_school_zone_boundaries(hhmm, active, children):
    at = datetime(2027, 1, 5, hhmm[0], hhmm[1], tzinfo=CHICAGO)
    out = lc.school_zone_status(at, is_school_day=True,
                                school_break_code=0)
    assert out["school_zone"]["active"] is active
    assert out["school_zone"][
        "children_present_20mph_window_active"] is children


def test_school_zone_non_school_day_and_park_hours():
    at = datetime(2026, 12, 28, 13, 0, tzinfo=CHICAGO)  # winter break
    out = lc.school_zone_status(at)  # real CPS calendar
    assert out["calendar_known"] is True
    assert out["is_school_day"] is False
    assert out["school_zone"]["active"] is False
    assert out["park_zone"]["typically_active"] is True
    night = lc.school_zone_status(
        datetime(2026, 12, 28, 23, 30, tzinfo=CHICAGO),
        is_school_day=False, school_break_code=2)
    assert night["park_zone"]["typically_active"] is False


# ---------------------------------------------------------------------------
# TomTom client (fake http_get; key handling)
# ---------------------------------------------------------------------------

def test_tomtom_no_key_no_network(monkeypatch):
    monkeypatch.delenv("TOMTOM_API_KEY", raising=False)

    def boom(*args):
        raise AssertionError("network called without a key")

    out = lc.tomtom_conditions(LAT, LON, http_get=boom)
    assert out["status"] == "not_configured"
    assert out["incidents"] == [] and out["construction"] == []


def test_tomtom_flow_incidents_construction_split():
    calls = []

    def fake_get(url, params, timeout):
        calls.append((url, params))
        if "flowSegmentData" in url:
            return {"flowSegmentData": {
                "currentSpeed": 16, "freeFlowSpeed": 48,
                "currentTravelTime": 90, "freeFlowTravelTime": 30,
                "confidence": 0.9, "roadClosure": False}}
        return {"incidents": [
            {"geometry": {"type": "Point",
                          "coordinates": [LON, LAT]},
             "properties": {"id": "a", "iconCategory": 9,
                            "magnitudeOfDelay": 2,
                            "events": [{"description": "Roadworks"}],
                            "from": "A St", "to": "B St",
                            "length": 300, "delay": None,
                            "roadNumbers": []}},
            {"geometry": {"type": "LineString",
                          "coordinates": [[LON, LAT],
                                          [LON + 0.01, LAT]]},
             "properties": {"id": "b", "iconCategory": 1,
                            "magnitudeOfDelay": 3,
                            "events": [{"description": "Accident"}],
                            "length": 100, "delay": 240,
                            "roadNumbers": ["I-90"]}},
        ]}

    out = lc.tomtom_conditions(LAT, LON, 2000, api_key="test-key",
                               http_get=fake_get)
    assert out["status"] == "ok"
    assert out["flow"]["speed_ratio"] == pytest.approx(0.333, abs=0.01)
    assert out["flow"]["congestion"] == "severe"
    assert out["incident_count"] == 2
    assert out["construction_count"] == 1
    assert out["construction"][0]["category"] == "road_works"
    assert "test-key" not in str(out)
    # bbox is minLon,minLat,maxLon,maxLat.
    bbox = [c for c in calls if "incidentDetails" in c[0]][0][1]["bbox"]
    parts = [float(x) for x in bbox.split(",")]
    assert parts[0] < LON < parts[2] and parts[1] < LAT < parts[3]
    # Second call is a cache hit (no extra upstream calls).
    out2 = lc.tomtom_conditions(LAT, LON, 2000, api_key="test-key",
                                http_get=fake_get)
    assert out2["cache"] == "hit" and len(calls) == 2


def test_tomtom_error_never_leaks_key():
    def fake_get(url, params, timeout):
        raise RuntimeError(f"GET {url}?key={params['key']} failed")

    out = lc.tomtom_conditions(LAT, LON, api_key="sekrit-key",
                               http_get=fake_get)
    assert out["status"] == "unavailable"
    assert "sekrit-key" not in str(out)


# ---------------------------------------------------------------------------
# Camera status feed diff
# ---------------------------------------------------------------------------

def _cam(key, name="A AND B", lat=41.88, lon=-87.63, **kw):
    return {"key": key, "type": "red_light", "name": name,
            "approaches": ["NB"], "go_live_date": "2020-01-01",
            "recent_go_live": False, "latitude": lat,
            "longitude": lon, **kw}


def test_diff_camera_feeds_all_change_kinds():
    old = [_cam("red_light:a"), _cam("red_light:b"),
           _cam("red_light:c"), _cam("red_light:d")]
    new = [_cam("red_light:a"),                                  # same
           _cam("red_light:c", lat=41.89),                       # moved
           _cam("red_light:d", approaches=["SB"],
                recent_go_live=True),                            # changed
           _cam("red_light:e")]                                  # new
    diff = lc.diff_camera_feeds(old, new)
    assert [c["key"] for c in diff["new"]] == ["red_light:e"]
    assert [c["key"] for c in diff["removed"]] == ["red_light:b"]
    assert [c["key"] for c in diff["moved"]] == ["red_light:c"]
    assert diff["moved"][0]["moved_m"] > 50
    assert [c["key"] for c in diff["changed"]] == ["red_light:d"]
    assert set(diff["changed"][0]["fields"]) == {
        "approaches", "recent_go_live"}


def test_camera_status_snapshot_no_refresh(client):
    r = client.get("/live/cameras/status", params={"limit": 5})
    assert r.status_code == 200
    body = r.json()
    assert body["counts"]["total"] > 100
    assert body["counts"]["red_light"] > 0
    assert body["counts"]["speed"] > 0
    assert isinstance(body["stale"], bool)
    assert body["refresh"]["performed"] is False
    assert len(body["cameras"]) == 5
    assert all("status" in c for c in body["cameras"])
    assert body["adjustment_applied"] is False


def test_camera_status_refresh_diffs_and_throttles(client, monkeypatch):
    fake_live = [_cam("red_light:brand new", name="NEW AND CAM",
                      recent_go_live=True),
                 {"key": "speed:chi999", "type": "speed",
                  "name": "1 N TEST AVE", "location_id": "CHI999",
                  "approaches": ["NB"], "go_live_date": "2026-12-20",
                  "recent_go_live": True, "latitude": 41.9,
                  "longitude": -87.65}]
    monkeypatch.setattr(router_mod, "fetch_live_cameras",
                        lambda: fake_live)
    r = client.get("/live/cameras/status",
                   params={"refresh": "true", "limit": 10})
    assert r.status_code == 200
    body = r.json()
    assert body["refresh"]["performed"] is True
    assert body["stale"] is False
    assert body["counts"]["total"] == 2
    assert body["counts"]["new"] == 2
    assert body["counts"]["removed"] > 100  # vs the held snapshot
    statuses = {c["key"]: c["status"] for c in body["cameras"]}
    assert statuses["red_light:brand new"] == "new"
    # Immediate second refresh is throttled by the min interval.
    monkeypatch.setenv("REDUNATOR_CAMERA_REFRESH_MIN_INTERVAL_S",
                       "3600")
    r2 = client.get("/live/cameras/status",
                    params={"refresh": "true"})
    assert r2.json()["refresh"]["performed"] is False
    assert "3600" in r2.json()["refresh"]["skipped_reason"]


def test_camera_status_refresh_failure_keeps_snapshot(client,
                                                      monkeypatch):
    def boom():
        raise RuntimeError("portal down")

    monkeypatch.setattr(router_mod, "fetch_live_cameras", boom)
    r = client.get("/live/cameras/status",
                   params={"refresh": "true", "limit": 3})
    assert r.status_code == 200
    body = r.json()
    assert body["refresh"]["performed"] is False
    assert "RuntimeError" in body["refresh"]["error"]
    assert body["counts"]["total"] > 100  # last snapshot still served


def test_camera_status_validation(client):
    for params in ({"camera_type": "drone"}, {"status": "flashing"},
                   {"limit": 0}, {"limit": "many"}, {"offset": -1}):
        r = client.get("/live/cameras/status", params=params)
        assert r.status_code == 400, params


# ---------------------------------------------------------------------------
# User camera reports
# ---------------------------------------------------------------------------

def _unique_camera():
    return f"TEST{uuid.uuid4().hex[:8].upper()}"


def _report(client, camera_id, minutes_ago=5, report_type="flashing"):
    observed = (datetime.now(timezone.utc)
                - timedelta(minutes=minutes_ago))
    return client.post("/live/cameras/reports", json={
        "camera_id": camera_id, "report_type": report_type,
        "observed_at": observed.isoformat()})


def test_camera_report_threshold_moderation(client):
    camera = _unique_camera()
    r1 = _report(client, camera, minutes_ago=30)
    assert r1.status_code == 201
    assert r1.json()["moderation_status"] == "pending"
    assert r1.json()["aggregate_published"] is False
    assert r1.json()["known_camera"] is False
    r2 = _report(client, camera, minutes_ago=20)
    assert r2.json()["moderation_status"] == "pending"
    # Below threshold: the cell is suppressed entirely.
    agg = client.get("/live/cameras/reports",
                     params={"camera_id": camera}).json()
    assert agg["approved"] == []
    assert agg["suppressed_pending_cells"] == 1
    # Third deduped report promotes the cell to approved.
    r3 = _report(client, camera, minutes_ago=10)
    assert r3.json()["moderation_status"] == "approved"
    assert r3.json()["aggregate_published"] is True
    assert r3.json()["cell_report_count"] == 3
    agg = client.get("/live/cameras/reports/aggregate",
                     params={"camera_id": camera}).json()
    assert agg["approved_cell_count"] == 1
    cell = agg["approved"][0]
    assert cell["camera_id"] == camera
    assert cell["report_type"] == "flashing"
    assert cell["count"] == 3
    assert cell["moderation_status"] == "approved"
    assert "distinct observed minutes" in agg["distinct_definition"]


def test_camera_report_dedupe_same_minute(client):
    camera = _unique_camera()
    observed = (datetime.now(timezone.utc)
                - timedelta(minutes=15)).replace(second=5)
    payload = {"camera_id": camera, "report_type": "out",
               "observed_at": observed.isoformat()}
    r1 = client.post("/live/cameras/reports", json=payload)
    assert r1.status_code == 201 and r1.json()["deduped"] is False
    payload["observed_at"] = observed.replace(second=50).isoformat()
    r2 = client.post("/live/cameras/reports", json=payload)
    assert r2.status_code == 200 and r2.json()["deduped"] is True
    assert r2.json()["cell_report_count"] == 1


@pytest.mark.parametrize("payload", [
    {"camera_id": "1413", "report_type": "flashing",
     "observed_at": "2026-12-28T12:00:00-06:00", "note": "hi"},
    {"camera_id": "1413", "report_type": "flashing",
     "observed_at": "2026-12-28T12:00:00-06:00",
     "latitude": 41.88, "longitude": -87.63},
    {"camera_id": "1413", "report_type": "broken",
     "observed_at": "2026-12-28T12:00:00-06:00"},
    {"camera_id": "", "report_type": "out",
     "observed_at": "2026-12-28T12:00:00-06:00"},
    {"camera_id": "1413", "report_type": "out",
     "observed_at": "2026-12-28T12:00:00"},          # naive
    {"camera_id": "1413", "report_type": "out"},     # no time
])
def test_camera_report_allowlist_validation(client, payload):
    r = client.post("/live/cameras/reports", json=payload)
    assert r.status_code == 400
    assert r.json()["error"] == "invalid_parameters"


def test_camera_report_time_bounds(client):
    future = datetime.now(timezone.utc) + timedelta(hours=3)
    r = client.post("/live/cameras/reports", json={
        "camera_id": _unique_camera(), "report_type": "new",
        "observed_at": future.isoformat()})
    assert r.status_code == 400
    old = datetime.now(timezone.utc) - timedelta(days=8)
    r = client.post("/live/cameras/reports", json={
        "camera_id": _unique_camera(), "report_type": "removed",
        "observed_at": old.isoformat()})
    assert r.status_code == 400


def test_camera_report_throttle(client, monkeypatch):
    monkeypatch.setenv("REDUNATOR_CAMERA_REPORTS_PER_HOUR", "2")
    camera = _unique_camera()
    assert _report(client, camera, 30).status_code == 201
    assert _report(client, camera, 20).status_code == 201
    r = _report(client, camera, 10)
    assert r.status_code == 429
    assert r.headers.get("retry-after")


def test_camera_reports_table_has_no_identity_columns(client):
    from backend.storage import get_store

    store = get_store()
    conn = sqlite3.connect(str(store.db_path))
    try:
        cols = [row[1] for row in conn.execute(
            "PRAGMA table_info(camera_reports)")]
    finally:
        conn.close()
    assert cols == ["id", "camera_id", "report_type", "observed_at",
                    "observed_at_utc", "observed_hour",
                    "moderation_status"]


def test_camera_reports_aggregate_validation(client):
    for params in ({"report_type": "broken"}, {"window_hours": 0},
                   {"window_hours": "week"}):
        r = client.get("/live/cameras/reports", params=params)
        assert r.status_code == 400, params


# ---------------------------------------------------------------------------
# Hourly validation prep (report only)
# ---------------------------------------------------------------------------

def test_hourly_validation_prep_no_flip(client):
    r = client.get("/live/hourly_validation/prep")
    assert r.status_code == 200
    body = r.json()
    assert body["serving"]["adjustment_applied"] is False
    assert body["serving"]["flip_performed"] is False
    assert body["ground_truth"]["hourly_labels_available"] is False
    artifacts = {a["file"]: a for a in body["artifacts"]}
    assert artifacts["hourly_validation_live.json"]["present"] is True
    assert artifacts["hourly_validation_live.json"]["variants"]
    verdict = str(body["live_adjustment_verdict"])
    assert "DO NOT SHIP" in verdict
    assert body["next_steps"]
    assert "ticket_feedback_total" in body["local_signal_counts"]
