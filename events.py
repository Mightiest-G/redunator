#!/usr/bin/env python3
"""Redunator Phase 3 — EVENT-EXIT SURGE layer (Track 2).

Applies a conservative surge factor to the CURRENT hour of a
camera-day when a big event at Wrigley Field, Soldier Field, or the
United Center has just ended nearby: event exits are exactly when
violation spikes happen, and the surge only touches hours inside the
exit window, for cameras near the venue.

Data
----
``data/events.json`` (written by ``scripts/fetch_events.py`` from
Ticketmaster; refresh it on a schedule — see the module docstring
of that script and WORK-TRACK2-INTEGRATION.md). Each event carries
an id, venue name, venue lat/lon, start, end, and whether the end
was estimated from a per-type duration assumption.

``data/camera_coords_manual.csv`` holds hand-geocoded coordinates
for the 4 cameras that never have coordinates anywhere (1623, 2552,
2592, 2662); ``camera_coords`` reads it alongside the segment map
and only uses it for cameras the map does not cover (see
WORK-TRACK2-GEOCODE.md for the per-camera sources and checks).

Surge magnitude — UNVALIDATED PRIOR
-----------------------------------
``EVENT_SURGE_FACTOR = 1.10``. This is a GUESS, not a measured
effect: no hourly ground truth exists to fit it against (source
data is DAILY counts only; hourly numbers are proxy estimates, and
the surge acts on estimates). It was chosen small on purpose:

* The weather-delta layer's own clip range is [1/1.25, 1.25], and
  the weather multiplier's largest single step is 1.15 for 5 mm of
  rain — a 1.10 event prior sits inside the range of adjustments
  the system already treats as plausible, and below the largest
  weather step, so it cannot dominate the prediction.
* Event exits plausibly raise violations (more cars, more rushing,
  more unfamiliar drivers) but the effect has never been measured
  on this data, so the prior must be small enough that being wrong
  costs little: at most a 10% lift on one hour, renormalised so the
  daily total is unchanged (the live_adjust pattern).
* Multiple simultaneous events do NOT stack — one surge is applied
  at most, whatever the overlap. There is no evidence that two
  events at the same venue exit additively, and stacking priors
  would compound an unmeasured guess.

Validate before raising it: compare predicted vs observed daily
counts on event days vs matched non-event days once the feed has
run, or A/B the factor in the backtest harness. Until then 1.10
stands, and every response that applies it must say so.

Window and radius — also priors, also configurable
--------------------------------------------------
* ``EVENT_EXIT_WINDOW_HOURS = 2.0``: the surge applies to hours
  overlapping [event end, event end + 2h). Two hours covers the
  main egress pulse for a 20k-seat arena / 60k-seat stadium without
  claiming the whole evening.
* ``EVENT_RADIUS_M = 2000``: a camera gets the surge only within
  2 km of the venue. Justification, measured on
  ``data/hourly/processed/camera_segment_map.csv`` (361 cameras):
  2 km captures 6 cameras at Wrigley (Irving Park / Western /
  Ashland), 4 at Soldier Field (Roosevelt / Jackson), 8 at the
  United Center (Madison / Western) — the arterials that actually
  carry venue egress. At 1 km Soldier Field captures ZERO cameras
  (its nearest camera is ~1.3 km away), so a tighter radius would
  silently disable the feed for the biggest venue; at 3 km the
  counts jump to 21 / 8 / 20, which is no longer "near the venue"
  but half the North Side. 2 km is the smallest radius that covers
  all three venues' egress arterials.

Failure behaviour
-----------------
A missing, empty, or corrupt events file means NO surge is applied
(factor 1.0, predictions unchanged) — never an error. The load
failure is logged once (``logging.warning``) and cached, so a bad
file cannot spam the log on every request.

Usage:
    from events import event_surge_factor, events_active_at
    f = event_surge_factor(41.8812, -87.6742,
                           datetime(2026, 12, 3, 22, 0, tzinfo=CHICAGO_TZ))
    # 1.10 inside the Bulls exit window near the United Center, else 1.0
"""

from __future__ import annotations

import json
import logging
import math
import os
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

CHICAGO_TZ = ZoneInfo("America/Chicago")

BASE = Path(__file__).resolve().parent
DEFAULT_EVENTS_PATH = BASE / "data" / "events.json"
SEGMENT_MAP_PATH = BASE / "data" / "hourly" / "processed" / "camera_segment_map.csv"
# Manual coordinates for the 4 cameras that never have coordinates
# anywhere (1623, 2552, 2592, 2662) — geocoded 2026-12-03, see
# data/camera_coords_manual.csv and WORK-TRACK2-GEOCODE.md. Read
# alongside the segment map, never instead of it: the supplement only
# fills cameras the map does not already cover.
MANUAL_COORDS_PATH = BASE / "data" / "camera_coords_manual.csv"
# Chicago bounds (same as validate_camera_assets.py); a manual row
# outside them is ignored, never trusted.
MANUAL_LAT_MIN, MANUAL_LAT_MAX = 41.6, 42.1
MANUAL_LON_MIN, MANUAL_LON_MAX = -87.9, -87.5

# --- Configurable constants (env-overridable; see module docstring) ---
# UNVALIDATED PRIOR — see "Surge magnitude" above. Do not raise
# without a measured event-day effect.
EVENT_SURGE_FACTOR = float(os.environ.get(
    "REDUNATOR_EVENT_SURGE_FACTOR", "1.10"))
# Hours after an event's end during which the exit surge applies.
EVENT_EXIT_WINDOW_HOURS = float(os.environ.get(
    "REDUNATOR_EVENT_EXIT_WINDOW_HOURS", "2.0"))
# Metres from a venue within which a camera gets the surge.
EVENT_RADIUS_M = float(os.environ.get(
    "REDUNATOR_EVENT_RADIUS_M", "2000"))

EARTH_RADIUS_M = 6371000.0

logger = logging.getLogger(__name__)

_cache: dict = {}


def _haversine_m(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    """Great-circle distance in metres (same math as live_adjust)."""
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2.0) ** 2 + math.cos(p1) * math.cos(p2) \
        * math.sin(dl / 2.0) ** 2
    return 2.0 * EARTH_RADIUS_M * math.asin(math.sqrt(min(max(a, 0.0), 1.0)))


def _parse_dt(value):
    """Parse an ISO-8601 timestamp from events.json into an aware
    Chicago datetime. Returns None when unparseable."""
    if not isinstance(value, str):
        return None
    try:
        dt = datetime.fromisoformat(value)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=CHICAGO_TZ)
    return dt.astimezone(CHICAGO_TZ)


def load_events(path: str | Path | None = None) -> list[dict]:
    """Load and normalise events from ``data/events.json``.

    Returns a list of dicts with keys: id, name, venue, latitude,
    longitude, start, end (aware Chicago datetimes), end_estimated,
    event_type, status. Events missing a venue, coordinates, start,
    or end are skipped (logged at debug level).

    Missing / unreadable / malformed file -> [] (NO surge applied,
    never an error). The result — including the failure — is cached
    per path + file mtime, so a re-fetched file is picked up without
    a restart while a bad file is not re-parsed on every request.
    """
    env_path = os.environ.get("REDUNATOR_EVENTS_PATH")
    path = Path(path or env_path or DEFAULT_EVENTS_PATH)
    key = str(path)
    try:
        mtime = path.stat().st_mtime
    except OSError:
        if _cache.get(key, {}).get("missing_logged"):
            return []
        logger.warning(
            "events feed: %s not found — no event surge will be "
            "applied (normal predictions)", path)
        _cache[key] = {"missing_logged": True, "events": []}
        return []
    cached = _cache.get(key)
    if cached and cached.get("mtime") == mtime:
        return cached["events"]
    try:
        raw = json.loads(path.read_text())
    except (OSError, ValueError) as e:
        logger.warning(
            "events feed: %s unreadable (%s) — no event surge will "
            "be applied (normal predictions)", path, e)
        _cache[key] = {"mtime": mtime, "events": []}
        return []
    events: list[dict] = []
    if isinstance(raw, dict):
        raw_events = raw.get("events") or []
    elif isinstance(raw, list):
        raw_events = raw
    else:
        raw_events = []
    for rec in raw_events:
        if not isinstance(rec, dict):
            continue
        try:
            lat = float(rec["latitude"])
            lon = float(rec["longitude"])
        except (KeyError, TypeError, ValueError):
            continue
        start = _parse_dt(rec.get("start"))
        end = _parse_dt(rec.get("end"))
        if start is None or end is None or end <= start:
            continue
        events.append({
            "id": str(rec.get("id") or ""),
            "name": str(rec.get("name") or ""),
            "venue": str(rec.get("venue") or ""),
            "latitude": lat,
            "longitude": lon,
            "start": start,
            "end": end,
            "end_estimated": bool(rec.get("end_estimated")),
            "event_type": str(rec.get("event_type") or ""),
            "status": str(rec.get("status") or ""),
        })
    events.sort(key=lambda e: e["start"])
    _cache[key] = {"mtime": mtime, "events": events}
    return events


def _hour_bucket(at: datetime) -> tuple[datetime, datetime]:
    """(bucket_start, bucket_end) for the Chicago hour containing
    ``at``."""
    start = at.astimezone(CHICAGO_TZ).replace(
        minute=0, second=0, microsecond=0)
    return start, start + timedelta(hours=1)


def events_active_at(at: datetime, path: str | Path | None = None,
                     window_hours: float | None = None) -> list[dict]:
    """Events whose exit window overlaps the hour containing ``at``.

    An event's exit window is [end, end + window_hours). It is
    active for an hour when the window overlaps that hour's bucket
    [H:00, H+1:00) — so an event ending 21:30 with a 2h window
    (until 23:30) is active for hours 21, 22 and 23, not hour 0.
    Each returned event carries its ``exit_window_end``.
    """
    window = (EVENT_EXIT_WINDOW_HOURS if window_hours is None
              else float(window_hours))
    bucket_start, bucket_end = _hour_bucket(at)
    active = []
    for ev in load_events(path):
        exit_end = ev["end"] + timedelta(hours=window)
        if ev["end"] < bucket_end and exit_end > bucket_start:
            active.append({**ev, "exit_window_end": exit_end})
    return active


def event_surge_factor(lat: float, lon: float, at: datetime,
                       path: str | Path | None = None,
                       window_hours: float | None = None,
                       radius_m: float | None = None,
                       surge_factor: float | None = None) -> float:
    """Surge factor for a camera at (lat, lon) at time ``at``.

    ``EVENT_SURGE_FACTOR`` (default 1.10 — UNVALIDATED PRIOR, see
    module docstring) when at least one event's exit window overlaps
    ``at``'s hour AND the camera is within ``radius_m`` (default
    2 km) of that event's venue; 1.0 otherwise. Multiple events do
    not stack. Missing/empty/corrupt events file -> 1.0.
    """
    radius = EVENT_RADIUS_M if radius_m is None else float(radius_m)
    factor = (EVENT_SURGE_FACTOR if surge_factor is None
              else float(surge_factor))
    try:
        lat_f, lon_f = float(lat), float(lon)
    except (TypeError, ValueError):
        return 1.0
    for ev in events_active_at(at, path=path, window_hours=window_hours):
        if _haversine_m(lat_f, lon_f, ev["latitude"],
                        ev["longitude"]) <= radius:
            return factor
    return 1.0


def event_surge_detail(lat: float, lon: float, at: datetime,
                       path: str | Path | None = None,
                       window_hours: float | None = None,
                       radius_m: float | None = None,
                       surge_factor: float | None = None) -> dict:
    """Factor plus the audit trail: which events matched, their
    distances, and the parameters used. For the API response block."""
    radius = EVENT_RADIUS_M if radius_m is None else float(radius_m)
    factor = (EVENT_SURGE_FACTOR if surge_factor is None
              else float(surge_factor))
    matched = []
    try:
        lat_f, lon_f = float(lat), float(lon)
    except (TypeError, ValueError):
        return {"factor": 1.0, "applied": False, "events": [],
                "radius_m": radius,
                "surge_factor": factor,
                "window_hours": (EVENT_EXIT_WINDOW_HOURS
                                 if window_hours is None
                                 else float(window_hours)),
                "note": "invalid camera coordinates"}
    for ev in events_active_at(at, path=path, window_hours=window_hours):
        dist = _haversine_m(lat_f, lon_f, ev["latitude"],
                            ev["longitude"])
        if dist <= radius:
            matched.append({
                "id": ev["id"], "name": ev["name"], "venue": ev["venue"],
                "event_type": ev["event_type"],
                "end": ev["end"].isoformat(),
                "exit_window_end": ev["exit_window_end"].isoformat(),
                "end_estimated": ev["end_estimated"],
                "distance_m": round(dist, 1),
            })
    return {
        "factor": factor if matched else 1.0,
        "applied": bool(matched),
        "events": matched,
        "radius_m": radius,
        "surge_factor": factor,
        "window_hours": (EVENT_EXIT_WINDOW_HOURS if window_hours is None
                         else float(window_hours)),
        "prior_note": ("UNVALIDATED PRIOR: 1.10 is a conservative "
                       "guess, not a measured event-day effect; "
                       "hourly numbers are estimates (estimate=True)"),
    }


def all_camera_coords(path: str | Path | None = None
                      ) -> dict[str, tuple[float, float]]:
    """Full {camera_id: (lat, lon)} map from camera_segment_map.csv,
    with the manual supplement (data/camera_coords_manual.csv)
    filling the cameras the map does not cover — the 4 cameras that
    never have coordinates anywhere (1623, 2552, 2592, 2662). A
    manual row only fills a missing camera, never overrides the map,
    and only inside Chicago bounds. Cached. Shared loader: the
    /live/risk router (backend/routers/live.py) uses this too, so
    both paths resolve the same coordinates from the same files."""
    if "segmap" not in _cache:
        coords: dict[str, tuple[float, float]] = {}
        try:
            import csv
            with open(path or SEGMENT_MAP_PATH, newline="") as f:
                for row in csv.DictReader(f):
                    try:
                        coords[str(row["camera_id"])] = (
                            float(row["latitude"]),
                            float(row["longitude"]))
                    except (KeyError, TypeError, ValueError):
                        continue
        except OSError as e:
            logger.warning("events feed: segment map unreadable (%s)", e)
        # Manual supplement: only fills cameras the map lacks.
        # (Skip '#' comment lines: the file carries provenance notes.)
        try:
            import csv
            with open(MANUAL_COORDS_PATH, newline="") as f:
                rows = (ln for ln in f
                        if not ln.lstrip().startswith("#"))
                for row in csv.DictReader(rows):
                    try:
                        lat = float(row["latitude"])
                        lon = float(row["longitude"])
                    except (KeyError, TypeError, ValueError):
                        continue
                    if not (MANUAL_LAT_MIN <= lat <= MANUAL_LAT_MAX
                            and MANUAL_LON_MIN <= lon <= MANUAL_LON_MAX):
                        logger.warning(
                            "events feed: manual coords for camera %s "
                            "outside Chicago bounds, ignored",
                            row.get("camera_id"))
                        continue
                    coords.setdefault(str(row["camera_id"]), (lat, lon))
        except OSError as e:
            logger.warning("events feed: manual coords unreadable (%s)", e)
        _cache["segmap"] = coords
    return _cache["segmap"]


def camera_coords(camera_id: str, path: str | Path | None = None
                  ) -> tuple[float, float] | None:
    """(lat, lon) for a camera id, or None when the camera has no
    coordinates row. See all_camera_coords() for the sources."""
    return all_camera_coords(path).get(str(camera_id))


def clear_cache() -> None:
    """Test helper: drop the events/segment-map caches."""
    _cache.clear()
