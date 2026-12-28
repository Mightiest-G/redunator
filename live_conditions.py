#!/usr/bin/env python3
"""Live-conditions building blocks (audit-only, 2026-12-28).

Pure-ish helpers behind ``GET /live/conditions``,
``GET /live/cameras/status`` and ``GET /live/hourly_validation/prep``
(backend/routers/live_conditions.py). Everything here is CONTEXT:
nothing in this module changes serving math, and the endpoints that
use it return ``adjustment_applied: false`` — the live adjustment
still does not ship (see LIVE_CONTRACT.md / hourly_validation_live.json
verdict DO NOT SHIP).

Sources, all pre-existing feeds (no new vendor, no SeatGeek):
  * Weather — Open-Meteo via live_signals.collect_live_signals
    (router side; this module only shapes the result).
  * Traffic / incidents / construction — TomTom Traffic Flow
    (flowSegmentData, same endpoint family as live_signals'
    tomtom-flow) + Traffic Incidents incidentDetails v5, ONLY when
    ``TOMTOM_API_KEY`` is set in the environment. No key -> an
    explicit ``not_configured`` section, never invented traffic.
    The key is read from the environment, sent only to
    api.tomtom.com, and never returned or logged: upstream errors
    are reduced to an HTTP status / exception type because a
    requests exception string can embed the request URL (and with
    it the key).
  * Events — data/events.json (scripts/fetch_events.py, weekly).
  * Closures — data/closures.json (scripts/fetch_closures.py, CDOT
    permits pubx-yq2d, weekly) via closures.nearby_closures.
  * Camera status — data/cameras_snapshot.json +
    data/camera_changes.json (scripts/fetch_cameras.py: Chicago
    portal thvf-6diy red-light + 4i42-qv3h speed locations, weekly),
    with an optional live re-fetch from the same portal datasets
    reusing that script's parser/diff.
  * School zones — Chicago Children's Safety Zone hours (CDOT:
    school zones 07:00-19:00 on school days Mon-Fri, 20 mph when
    children present 07:00-16:00; park zones typically
    06:00-23:00 daily, individual park hours vary) crossed with the
    CPS calendar in features.cps_school_flags. The camera snapshot
    does not say whether a given speed camera is a school-zone or
    park-zone camera, so the answer is zone-type-conditional and
    says so — it never asserts a specific camera is enforcing.

Freshness is reported, never smoothed over: every section carries
source / fetched_at / age_seconds / stale, with stale thresholds
matched to each feed's refresh cadence (weekly files go stale after
8 days = one missed Sunday refresh + grace).
"""

from __future__ import annotations

import json
import math
import os
import threading
import time
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

CHICAGO_TZ = ZoneInfo("America/Chicago")
UTC = timezone.utc
ROOT = Path(__file__).resolve().parent
DATA = ROOT / "data"

# Weekly GitHub refresh (Sundays) for events/closures/cameras files.
WEEKLY_FEED_STALE_S = 8 * 24 * 3600
TOMTOM_CACHE_TTL_S = 300  # incidents/flow move fast; 5 min is plenty
CAMERA_MOVED_THRESHOLD_M = 50.0  # same as scripts/fetch_cameras.py

# ---------------------------------------------------------------------------
# Small shared helpers
# ---------------------------------------------------------------------------


def haversine_m(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    p = math.radians
    dlat, dlon = p(lat2 - lat1), p(lon2 - lon1)
    h = (math.sin(dlat / 2) ** 2
         + math.cos(p(lat1)) * math.cos(p(lat2)) * math.sin(dlon / 2) ** 2)
    return 6371000 * 2 * math.asin(math.sqrt(min(max(h, 0.0), 1.0)))


def parse_iso(value) -> datetime | None:
    """ISO-8601 -> aware datetime (naive read as Chicago), else None."""
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        dt = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=CHICAGO_TZ)
    return dt


def feed_freshness(fetched_at: datetime | None, now: datetime,
                   stale_after_s: int) -> dict:
    """{fetched_at, age_seconds, stale, stale_after_seconds} — honest
    about a missing timestamp (stale, age unknown) instead of
    pretending the feed is fresh."""
    if fetched_at is None:
        return {"fetched_at": None, "age_seconds": None, "stale": True,
                "stale_after_seconds": stale_after_s}
    age = max(0.0, (now - fetched_at).total_seconds())
    return {"fetched_at": fetched_at.isoformat(),
            "age_seconds": round(age),
            "stale": age > stale_after_s,
            "stale_after_seconds": stale_after_s}


_json_cache: dict = {}
_json_lock = threading.Lock()


def load_json_cached(path: Path) -> dict | None:
    """JSON file cached by mtime; None when missing/unreadable."""
    try:
        mtime = path.stat().st_mtime
    except OSError:
        return None
    key = str(path)
    with _json_lock:
        hit = _json_cache.get(key)
        if hit and hit[0] == mtime:
            return hit[1]
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    with _json_lock:
        _json_cache[key] = (mtime, data)
    return data


# ---------------------------------------------------------------------------
# TomTom traffic flow + incidents/construction (only when a key exists)
# ---------------------------------------------------------------------------

TOMTOM_FLOW_URL = ("https://api.tomtom.com/traffic/services/4/"
                   "flowSegmentData/absolute/10/json")
TOMTOM_INCIDENTS_URL = ("https://api.tomtom.com/traffic/services/5/"
                        "incidentDetails")
# incidentDetails v5 iconCategory integers (TomTom Traffic API).
TOMTOM_CATEGORIES = {
    0: "unknown", 1: "accident", 2: "fog", 3: "dangerous_conditions",
    4: "rain", 5: "ice", 6: "jam", 7: "lane_closed",
    8: "road_closed", 9: "road_works", 10: "wind", 11: "flooding",
    12: "detour", 13: "cluster", 14: "broken_down_vehicle",
}
# String spellings (Orbis/newer payloads) normalised to the same labels.
_CATEGORY_ALIASES = {
    "dangerousconditions": "dangerous_conditions",
    "laneclosed": "lane_closed", "roadclosed": "road_closed",
    "roadworks": "road_works", "brokendownvehicle": "broken_down_vehicle",
}
TOMTOM_FIELDS = ("{incidents{type,geometry{type,coordinates},"
                 "properties{id,iconCategory,magnitudeOfDelay,"
                 "events{description,code},startTime,endTime,from,to,"
                 "length,delay,roadNumbers}}}")

_tomtom_cache: dict = {}
_tomtom_lock = threading.Lock()


def _category_label(raw) -> str:
    if isinstance(raw, int):
        return TOMTOM_CATEGORIES.get(raw, f"category_{raw}")
    text = str(raw or "unknown").strip()
    return _CATEGORY_ALIASES.get(text.lower().replace("_", ""), text.lower())


def _geometry_points(geometry) -> list[tuple[float, float]]:
    """(lat, lon) vertices from a GeoJSON Point/LineString geometry."""
    if not isinstance(geometry, dict):
        return []
    coords = geometry.get("coordinates")
    points: list[tuple[float, float]] = []

    def add(pair):
        try:
            lon, lat = float(pair[0]), float(pair[1])
        except (TypeError, ValueError, IndexError):
            return
        points.append((lat, lon))

    if geometry.get("type") == "Point":
        add(coords)
    elif isinstance(coords, list):
        for pair in coords:
            if isinstance(pair, (list, tuple)) and pair \
                    and isinstance(pair[0], (list, tuple)):
                for sub in pair:  # MultiLineString nesting
                    add(sub)
            else:
                add(pair)
    return points


def parse_tomtom_incidents(payload, lat: float, lon: float,
                           limit: int = 20) -> list[dict]:
    """Normalise an incidentDetails payload, nearest first.

    Distance is to the nearest geometry vertex (an approximation for
    LineStrings, labelled as such by the caller). Construction is
    category ``road_works`` — the caller splits it out.
    """
    incidents = (payload or {}).get("incidents") or []
    out = []
    for inc in incidents:
        if not isinstance(inc, dict):
            continue
        props = inc.get("properties") or {}
        points = _geometry_points(inc.get("geometry"))
        distance = (min(haversine_m(lat, lon, p[0], p[1]) for p in points)
                    if points else None)
        events = props.get("events") or []
        descriptions = [str(e.get("description")) for e in events
                        if isinstance(e, dict) and e.get("description")]
        out.append({
            "id": str(props.get("id") or ""),
            "category": _category_label(props.get("iconCategory")),
            "magnitude_of_delay": props.get("magnitudeOfDelay"),
            "description": descriptions[0] if descriptions else None,
            "from": props.get("from"),
            "to": props.get("to"),
            "road_numbers": props.get("roadNumbers") or [],
            "start_time": props.get("startTime"),
            "end_time": props.get("endTime"),
            "length_m": props.get("length", props.get("lengthInMeters")),
            "delay_s": props.get("delay", props.get("delayInSeconds")),
            "latitude": points[0][0] if points else None,
            "longitude": points[0][1] if points else None,
            "distance_m": round(distance) if distance is not None else None,
        })
    out.sort(key=lambda i: (i["distance_m"] is None,
                            i["distance_m"] or 0))
    return out[:limit]


def _bbox(lat: float, lon: float, radius_m: float) -> str:
    dlat = radius_m / 111_320.0
    dlon = radius_m / max(1.0, 111_320.0 * math.cos(math.radians(lat)))
    return (f"{lon - dlon:.6f},{lat - dlat:.6f},"
            f"{lon + dlon:.6f},{lat + dlat:.6f}")


def _default_http_get(url: str, params: dict, timeout: float) -> dict:
    """GET JSON; errors carry ONLY the HTTP status / exception type.

    A requests exception message can embed the full URL including
    the ``key`` parameter — it must never reach a response or a log.
    """
    import requests

    try:
        resp = requests.get(url, params=params, timeout=timeout,
                            headers={"User-Agent":
                                     "redunator-live-conditions/1.0"})
    except Exception as e:  # noqa: BLE001 - type only, see docstring
        raise RuntimeError(f"request failed ({type(e).__name__})") from None
    if resp.status_code != 200:
        raise RuntimeError(f"HTTP {resp.status_code}")
    try:
        return resp.json()
    except ValueError:
        raise RuntimeError("non-JSON response") from None


def _congestion_label(ratio: float | None) -> str | None:
    """Descriptive bucket from current/free-flow speed ratio.
    Heuristic label for display only — never fed to risk math."""
    if ratio is None:
        return None
    if ratio >= 0.9:
        return "free_flow"
    if ratio >= 0.7:
        return "moderate"
    if ratio >= 0.5:
        return "heavy"
    return "severe"


def tomtom_conditions(lat: float, lon: float, radius_m: float = 2000,
                      *, api_key: str | None = None, http_get=None,
                      now: datetime | None = None,
                      timeout: float = 10.0) -> dict:
    """Traffic flow + incidents + construction near a point.

    Key-gated: with no ``TOMTOM_API_KEY`` in the environment (and no
    explicit ``api_key`` argument) this makes NO network call and
    returns ``status: "not_configured"`` with empty lists. Results
    are cached in-process for ``TOMTOM_CACHE_TTL_S`` per rounded
    point+radius so a busy client cannot burn the daily quota.
    Partial failure (flow ok, incidents down, or vice versa) is
    ``status: "degraded"`` with the surviving half served.
    """
    now = now or datetime.now(UTC)
    key = api_key if api_key is not None else os.environ.get(
        "TOMTOM_API_KEY", "")
    base = {"source": "tomtom", "fetched_at": None, "stale": True,
            "flow": None, "incidents": [], "construction": [],
            "incident_count": 0, "construction_count": 0}
    if not key:
        return {**base, "status": "not_configured",
                "note": "TOMTOM_API_KEY is not set on the server; "
                        "traffic/incidents/construction are "
                        "unavailable (not zero — unknown)."}
    cache_key = (round(lat, 3), round(lon, 3), int(radius_m))
    with _tomtom_lock:
        hit = _tomtom_cache.get(cache_key)
        if hit and time.monotonic() - hit[0] < TOMTOM_CACHE_TTL_S:
            cached = dict(hit[1])
            cached["cache"] = "hit"
            return cached
    get = http_get or _default_http_get
    errors: list[str] = []
    flow = None
    try:
        payload = get(TOMTOM_FLOW_URL,
                      {"point": f"{lat},{lon}", "key": key}, timeout)
        seg = (payload or {}).get("flowSegmentData") or {}
        if "currentSpeed" not in seg:
            raise RuntimeError("unexpected flow payload")
        current = seg.get("currentSpeed")
        free = seg.get("freeFlowSpeed")
        ratio = (round(current / free, 3)
                 if isinstance(current, (int, float))
                 and isinstance(free, (int, float)) and free else None)
        flow = {
            "current_speed_mph": (round(current * 0.621371, 1)
                                  if isinstance(current, (int, float))
                                  else None),
            "free_flow_speed_mph": (round(free * 0.621371, 1)
                                    if isinstance(free, (int, float))
                                    else None),
            "speed_ratio": ratio,
            "congestion": _congestion_label(ratio),
            "current_travel_time_s": seg.get("currentTravelTime"),
            "free_flow_travel_time_s": seg.get("freeFlowTravelTime"),
            "confidence": seg.get("confidence"),
            "road_closure": seg.get("roadClosure"),
        }
    except Exception as e:  # noqa: BLE001 - sanitised by _default_http_get
        errors.append(f"flow: {str(e).replace(key, '[redacted]')}")
    incidents: list[dict] = []
    try:
        payload = get(TOMTOM_INCIDENTS_URL, {
            "key": key, "bbox": _bbox(lat, lon, radius_m),
            "fields": TOMTOM_FIELDS, "language": "en-US",
            "timeValidityFilter": "present",
        }, timeout)
        incidents = parse_tomtom_incidents(payload, lat, lon, limit=50)
    except Exception as e:  # noqa: BLE001
        errors.append(f"incidents: {str(e).replace(key, '[redacted]')}")
    construction = [i for i in incidents if i["category"] == "road_works"]
    if flow is None and errors and len(errors) == 2:
        status = "unavailable"
    elif errors:
        status = "degraded"
    else:
        status = "ok"
    result = {
        **base, "status": status,
        "fetched_at": now.isoformat(), "stale": status == "unavailable",
        "flow": flow, "incidents": incidents,
        "construction": construction,
        "incident_count": len(incidents),
        "construction_count": len(construction),
        "radius_m": int(radius_m),
        "distance_note": "incident distance_m is to the nearest "
                         "geometry vertex (approximation)",
        "cache": "miss",
    }
    if errors:
        result["errors"] = errors
    if status != "unavailable":
        with _tomtom_lock:
            _tomtom_cache[cache_key] = (time.monotonic(), dict(result))
    return result


def clear_tomtom_cache() -> None:
    """Test helper."""
    with _tomtom_lock:
        _tomtom_cache.clear()


# ---------------------------------------------------------------------------
# School-zone / park-zone active hours (Chicago speed cameras)
# ---------------------------------------------------------------------------

SCHOOL_BREAK_LABELS = {0: "in_session", 1: "summer", 2: "winter_break",
                       3: "spring_break", 4: "thanksgiving_break",
                       5: "non_attendance_day", 6: "weekend"}
_school_cache: dict = {}


def _cps_flags(on: date) -> tuple[bool | None, int | None]:
    """(is_school_day, school_break_code) from the CPS calendar in
    features.py; (None, None) when that calendar cannot be loaded —
    the caller then says calendar_known=false instead of guessing."""
    if on in _school_cache:
        return _school_cache[on]
    try:
        import pandas as pd

        from features import cps_school_flags

        flags = cps_school_flags(pd.Series([on.isoformat()]))
        row = flags.iloc[0]
        result = (bool(int(row["is_school_day"])),
                  int(row["school_break"]))
    except Exception:  # noqa: BLE001 - honest unknown, see docstring
        result = (None, None)
    _school_cache[on] = result
    return result


def school_zone_status(at: datetime, *,
                       is_school_day: bool | None = None,
                       school_break_code: int | None = None) -> dict:
    """Are Chicago speed-camera safety zones in their active hours?

    CDOT Children's Safety Zone hours: school zones enforce
    07:00-19:00 on school days (Mon-Fri), with a 20 mph limit
    07:00-16:00 when children are present (posted limit otherwise);
    park zones enforce during park hours, typically 06:00-23:00
    daily (individual parks vary). ``is_school_day`` comes from the
    CPS calendar (features.cps_school_flags) unless injected (tests).

    The camera snapshot carries no zone-type field, so this answers
    per zone type, not per camera: a speed camera near the point is
    enforcing now only if its (unknown here) zone type's window is
    active. Warning-period cameras (first 30 days after go-live)
    issue warnings, not fines — see recent_go_live in the camera
    status feed.
    """
    local = at.astimezone(CHICAGO_TZ)
    if is_school_day is None:
        is_school_day, school_break_code = _cps_flags(local.date())
    calendar_known = is_school_day is not None
    minutes = local.hour * 60 + local.minute
    school_active = bool(calendar_known and is_school_day
                         and 7 * 60 <= minutes < 19 * 60)
    children_window = bool(calendar_known and is_school_day
                           and 7 * 60 <= minutes < 16 * 60)
    park_typical = 6 * 60 <= minutes < 23 * 60
    return {
        "timezone": "America/Chicago",
        "local_time": local.isoformat(),
        "is_school_day": is_school_day,
        "school_break": (SCHOOL_BREAK_LABELS.get(school_break_code)
                         if school_break_code is not None else None),
        "calendar_known": calendar_known,
        "calendar_source": "CPS calendar (features.cps_school_flags)",
        "school_zone": {
            "active": school_active if calendar_known else None,
            "enforcement_window": "07:00-19:00 on school days (Mon-Fri)",
            "children_present_20mph_window_active": (
                children_window if calendar_known else None),
            "note": "20 mph applies 07:00-16:00 only when children "
                    "are present; the posted limit applies otherwise "
                    "and 16:00-19:00 (CDOT).",
        },
        "park_zone": {
            "typically_active": park_typical,
            "enforcement_window": "park hours, typically 06:00-23:00 "
                                  "daily",
            "note": "Individual park hours vary; the snapshot does "
                    "not record which speed cameras are school-zone "
                    "vs park-zone, so per-camera enforcement cannot "
                    "be asserted from this feed alone.",
        },
        "source": "CDOT Children's Safety Zone program hours + CPS "
                  "calendar",
    }


# ---------------------------------------------------------------------------
# Events / closures sections (existing weekly files)
# ---------------------------------------------------------------------------


def events_section(at: datetime, lat: float, lon: float,
                   radius_m: float, now: datetime,
                   limit: int = 10) -> dict:
    """Active / exit-window / upcoming events near a point, from
    data/events.json via events.load_events (missing/corrupt file
    degrades to an honest unavailable section, never an error)."""
    meta = load_json_cached(DATA / "events.json") or {}
    fetched = parse_iso(meta.get("fetched_at"))
    fresh = feed_freshness(fetched, now, WEEKLY_FEED_STALE_S)
    try:
        from events import EVENT_EXIT_WINDOW_HOURS, load_events

        events = load_events()
    except Exception:  # noqa: BLE001
        events, EVENT_EXIT_WINDOW_HOURS = [], 2.0
    active, exiting, upcoming = [], [], []
    for ev in events:
        dist = haversine_m(lat, lon, ev["latitude"], ev["longitude"])
        if dist > radius_m:
            continue
        item = {"id": ev["id"], "name": ev["name"], "venue": ev["venue"],
                "event_type": ev["event_type"],
                "start": ev["start"].isoformat(),
                "end": ev["end"].isoformat(),
                "end_estimated": ev["end_estimated"],
                "distance_m": round(dist)}
        if ev["start"] <= at < ev["end"]:
            active.append(item)
        elif ev["end"] <= at < ev["end"] + timedelta(
                hours=EVENT_EXIT_WINDOW_HOURS):
            exiting.append(item)
        elif at < ev["start"] <= at + timedelta(hours=24):
            upcoming.append(item)
    for lst in (active, exiting, upcoming):
        lst.sort(key=lambda e: e["distance_m"])
    return {
        "source": meta.get("source") or "data/events.json",
        "status": "ok" if meta else "unavailable",
        **fresh,
        "radius_m": int(radius_m),
        "active": active[:limit],
        "exit_window": exiting[:limit],
        "upcoming_next_24h": upcoming[:limit],
        "counts": {"active": len(active), "exit_window": len(exiting),
                   "upcoming_next_24h": len(upcoming)},
    }


def closures_section(at: datetime, lat: float, lon: float,
                     radius_m: float, now: datetime,
                     limit: int = 10) -> dict:
    """CDOT-permit closures near a point (closures.nearby_closures
    over data/closures.json) with the file's freshness attached."""
    meta = load_json_cached(DATA / "closures.json") or {}
    fetched = parse_iso(meta.get("fetched_at"))
    fresh = feed_freshness(fetched, now, WEEKLY_FEED_STALE_S)
    try:
        from closures import nearby_closures

        nearby = nearby_closures(lat, lon, at.date(),
                                 radius_m=radius_m, limit=limit)
    except Exception:  # noqa: BLE001
        nearby = []
    return {
        "source": meta.get("source") or "data/closures.json",
        "status": "ok" if meta else "unavailable",
        **fresh,
        "window": meta.get("window"),
        "radius_m": int(radius_m),
        "nearby": nearby,
        "note": "CDOT street-closure permits (Full/Partial/Curblane/"
                "Intermittent); permit dates, not live lane state.",
    }


# ---------------------------------------------------------------------------
# Camera status feed: snapshot + diff (existing portal ingest)
# ---------------------------------------------------------------------------

SNAPSHOT_PATH = DATA / "cameras_snapshot.json"
CHANGES_PATH = DATA / "camera_changes.json"


def camera_status_label(camera: dict, *, new_keys=(), moved_keys=()) -> str:
    """Presence-derived status. The portal location datasets carry
    no operational status field, so this never claims a camera is
    flashing/working — only that it is listed, newly listed, moved,
    or inside the 30-day warning-period proxy after go-live."""
    if camera.get("key") in new_keys:
        return "new"
    if camera.get("recent_go_live"):
        return "recent_go_live_warning_proxy"
    if camera.get("key") in moved_keys:
        return "moved"
    return "listed"


def diff_camera_feeds(old: list[dict], new: list[dict]) -> dict:
    """new / removed / moved / changed between two camera lists.

    Extends scripts/fetch_cameras.diff_cameras with ``changed``
    (same key, different name/approaches/go-live/recent flag) so a
    status-relevant edit is not invisible just because the camera
    did not move.
    """
    old_by = {c["key"]: c for c in old if c.get("key")}
    new_by = {c["key"]: c for c in new if c.get("key")}
    added = [new_by[k] for k in sorted(new_by.keys() - old_by.keys())]
    removed = [old_by[k] for k in sorted(old_by.keys() - new_by.keys())]
    moved, changed = [], []
    for k in sorted(old_by.keys() & new_by.keys()):
        before, after = old_by[k], new_by[k]
        try:
            dist = haversine_m(before["latitude"], before["longitude"],
                               after["latitude"], after["longitude"])
        except (KeyError, TypeError):
            dist = 0.0
        if dist > CAMERA_MOVED_THRESHOLD_M:
            moved.append({"key": k, "name": after.get("name"),
                          "type": after.get("type"),
                          "moved_m": round(dist, 1),
                          "from": [before.get("latitude"),
                                   before.get("longitude")],
                          "to": [after.get("latitude"),
                                 after.get("longitude")]})
        fields = [f for f in ("name", "approaches", "go_live_date",
                              "recent_go_live")
                  if before.get(f) != after.get(f)]
        if fields:
            changed.append({
                "key": k, "name": after.get("name"),
                "type": after.get("type"), "fields": fields,
                "before": {f: before.get(f) for f in fields},
                "after": {f: after.get(f) for f in fields},
            })
    return {"new": added, "removed": removed, "moved": moved,
            "changed": changed}


def load_camera_snapshot() -> dict:
    """The on-disk snapshot + last recorded changes (weekly ingest).

    Returns {cameras, fetched_at, source, changes, changes_checked_at}
    with empty/None fields when the files are missing — callers
    report that honestly instead of inventing a camera list.
    """
    snap = load_json_cached(SNAPSHOT_PATH) or {}
    changes_file = load_json_cached(CHANGES_PATH) or {}
    changes = {k: changes_file.get(k) or []
               for k in ("new", "removed", "moved")}
    # camera_changes.json predates the `changed` list; absence means
    # "not recorded", which the endpoint surfaces, not zero changes.
    changes["changed"] = changes_file.get("changed")
    return {
        "cameras": snap.get("cameras") or [],
        "fetched_at": parse_iso(snap.get("fetched_at")),
        "source": snap.get("source")
        or "Chicago open data thvf-6diy + 4i42-qv3h",
        "changes": changes,
        "changes_checked_at": parse_iso(changes_file.get("checked_at")),
    }


def fetch_live_cameras(today: date | None = None) -> list[dict]:
    """Live camera list from the Chicago portal, reusing the weekly
    ingest's parser (scripts/fetch_cameras.py) so the endpoint and
    the cron can never disagree on shape. Raises on fetch failure;
    the caller keeps serving the last snapshot and says so."""
    from scripts.fetch_cameras import fetch_all

    return fetch_all(today or datetime.now(CHICAGO_TZ).date())


def nearby_cameras(cameras: list[dict], lat: float, lon: float,
                   radius_m: float, camera_type: str | None = None,
                   limit: int = 10) -> list[dict]:
    out = []
    for cam in cameras:
        if camera_type and cam.get("type") != camera_type:
            continue
        try:
            dist = haversine_m(lat, lon, cam["latitude"],
                               cam["longitude"])
        except (KeyError, TypeError):
            continue
        if dist <= radius_m:
            out.append({**cam, "distance_m": round(dist),
                        "status": camera_status_label(cam)})
    out.sort(key=lambda c: c["distance_m"])
    return out[:limit]


# ---------------------------------------------------------------------------
# Hourly validation prep (report only — never flips serving)
# ---------------------------------------------------------------------------

HOURLY_ARTIFACTS = (
    "hourly_validation_live.json",
    "hourly_validation.json",
    "hourly_validation_2d.json",
    "hourly_validation_demand.json",
    "hourly_validation_adaptive.json",
)


def _variant_summary(variants) -> list[dict]:
    """[{name, mean_poisson_deviance, rmse, mae}] sorted best-first,
    tolerating the artifacts' slightly different variant shapes."""
    out = []
    if isinstance(variants, dict):
        for name, metrics in variants.items():
            if not isinstance(metrics, dict):
                continue
            out.append({
                "name": name,
                "mean_poisson_deviance": metrics.get(
                    "mean_poisson_deviance"),
                "rmse": metrics.get("rmse"),
                "mae": metrics.get("mae"),
            })
    out.sort(key=lambda v: (v["mean_poisson_deviance"] is None,
                            v["mean_poisson_deviance"] or 0))
    return out


def hourly_validation_prep(now: datetime | None = None,
                           root: Path = ROOT) -> dict:
    """Readiness report for validating the hourly layer properly.

    Summarises the existing validation artifacts (holdout, variant
    deviances, the live-adjustment DO NOT SHIP verdict) and lists
    what a real flip decision still needs. This NEVER changes
    serving: ``serving.flip_performed`` is always False and
    ``adjustment_applied`` stays False until Gabriel approves a
    flip on measured evidence. Hourly ground truth does not exist
    yet (portal data is daily; FOIA hourly counts unanswered), so
    every number here is a proxy-metric, labelled as such.
    """
    now = now or datetime.now(UTC)
    artifacts = []
    verdict = None
    for name in HOURLY_ARTIFACTS:
        path = root / name
        data = load_json_cached(path)
        if data is None:
            artifacts.append({"file": name, "present": False})
            continue
        variants = _variant_summary(data.get("variants"))
        entry = {
            "file": name, "present": True,
            "modified_at": datetime.fromtimestamp(
                path.stat().st_mtime, tz=UTC).isoformat(),
            "holdout": data.get("holdout"),
            "variants": variants,
            "best_variant": variants[0]["name"] if variants else None,
        }
        if isinstance(data.get("verdict"), dict):
            entry["verdict"] = data["verdict"]
            verdict = data["verdict"]
        artifacts.append(entry)
    return {
        "generated_at": now.isoformat(),
        "purpose": "prepare an hourly validation that could justify "
                   "flipping the live adjustment / hourly method; "
                   "this report flips nothing",
        "serving": {
            "adjustment_applied": False,
            "flip_performed": False,
            "hourly_values": "unadjusted estimates (estimate=true)",
            "flip_requires": [
                "hourly ground-truth labels (FOIA hourly counts) or "
                "an agreed proxy with pre-registered thresholds",
                "holdout win over the unadjusted baseline on "
                "deviance AND calibration, not one metric alone",
                "Gabriel's explicit approval to flip",
            ],
        },
        "ground_truth": {
            "hourly_labels_available": False,
            "note": "Chicago portal violation data is daily per "
                    "camera; hourly numbers are proxy estimates. "
                    "Crash-attributed camera-hours are the current "
                    "proxy (see artifacts' holdout blocks).",
            "label_schema_needed": {
                "camera_id": "portal camera id",
                "hour_start_chicago": "ISO-8601 with offset",
                "violations": "observed count that hour",
                "source": "foia | ticket_feedback | camera_reports",
            },
        },
        "artifacts": artifacts,
        "live_adjustment_verdict": verdict,
        "validation_design": {
            "split": "time holdout (train/profile strictly before "
                     "holdout start; no same-day leakage)",
            "metrics": ["mean_poisson_deviance", "rmse", "mae",
                        "per_hour_calibration pred/obs by hour",
                        "peak-hour accuracy"],
            "candidate_signals": [
                "open-meteo weather (live + forecast)",
                "tomtom flow speed ratio (key-gated)",
                "event exit windows", "cdot closures",
                "cta alerts (audit-only today)",
                "school-zone active hours for speed cameras",
                "user camera reports (aggregate, thresholded)",
                "ticket feedback by camera/hour",
            ],
            "guards": [
                "stale/missing signal must degrade to the "
                "unadjusted baseline exactly",
                "daily total stays the anchor; hourly renormalises",
                "pre-register the win threshold before looking at "
                "the holdout",
            ],
        },
        "next_steps": [
            "FOIA hourly counts land -> build camera-hour label "
            "table with the schema above",
            "re-run validate_live_adjust.py against real labels",
            "compare blend vs profile vs live-adjusted on the same "
            "holdout; report calibration by hour",
            "only then propose a serving flip to Gabriel with the "
            "numbers attached",
        ],
    }
