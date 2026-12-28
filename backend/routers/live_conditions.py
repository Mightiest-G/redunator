"""Live conditions / camera status / camera reports / hourly prep.

Added 2026-12-28. All audit-only context: nothing here changes
serving math and every response carries ``adjustment_applied:
false`` (the live adjustment still does not ship — LIVE_CONTRACT.md).

Endpoints
---------
* ``GET /live/conditions`` — one bundle near a point: Open-Meteo
  weather (existing live_signals providers), TomTom traffic flow /
  incidents / construction (only when TOMTOM_API_KEY is set, else an
  explicit not_configured section), events + CDOT closures (existing
  weekly files), CTA alerts (existing audit-only summary),
  school/park-zone active hours (CDOT hours x CPS calendar),
  nearby cameras from the portal snapshot, and approved user
  camera-report aggregates. Each section carries its own
  source/fetched_at/stale so a stale feed is never dressed as live.
* ``GET /live/cameras/status`` — camera feed diff from the Chicago
  data portal ingest (thvf-6diy + 4i42-qv3h via
  scripts/fetch_cameras.py): counts, new/removed/moved/changed,
  per-camera presence-derived status, cache + stale honesty. When
  the snapshot is stale (or ``refresh=true``) it re-fetches from
  the portal at most once per
  ``REDUNATOR_CAMERA_REFRESH_MIN_INTERVAL_S`` (default 3600) and
  diffs in memory; a failed refresh keeps serving the last
  snapshot and reports the error. It never writes the data files —
  the weekly cron remains the file writer.
* ``POST /live/cameras/reports`` + ``GET /live/cameras/reports``
  (alias ``.../reports/aggregate``) — user camera reports
  (flashing/out/new/removed), privacy-safe by construction:
  allowlist body of camera_id + report_type + observed_at only,
  no identity/IP/device stored (throttle IP is memory-only),
  minute dedupe, and reads are aggregate-only with a corroboration
  threshold of 3 deduped reports before a camera+type cell is
  published (moderation_status pending -> approved). "Distinct"
  means distinct observed minutes after dedupe, not proven
  distinct people — with no identity stored that cannot be proven,
  and the response says so.
* ``GET /live/hourly_validation/prep`` — hourly-validation
  readiness report over the existing artifacts. Report only:
  ``flip_performed: false``, serving unchanged.
"""

from __future__ import annotations

import os
import re
import sys
import threading
import time
from collections import deque
from datetime import datetime, timedelta, timezone
from pathlib import Path

from fastapi import APIRouter, Body, Query, Request
from fastapi.responses import JSONResponse

_PROJECT_ROOT = Path(__file__).resolve().parents[2]
if str(_PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(_PROJECT_ROOT))

from cta_alerts import alerts_summary  # noqa: E402
from live_conditions import (  # noqa: E402
    CHICAGO_TZ, UTC, WEEKLY_FEED_STALE_S, camera_status_label,
    closures_section, diff_camera_feeds, events_section,
    feed_freshness, fetch_live_cameras, hourly_validation_prep,
    load_camera_snapshot, nearby_cameras, school_zone_status,
    tomtom_conditions,
)
from live_signals import collect_live_signals, is_stale  # noqa: E402

from ..storage import get_store  # noqa: E402

router = APIRouter()

CHICAGO_LAT, CHICAGO_LON = 41.8781, -87.6298
REPORT_TYPES = ("flashing", "out", "new", "removed")
REPORT_THRESHOLD = 3
_REPORT_FIELDS = {"camera_id", "report_type", "observed_at"}
_CAMERA_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9:_-]{0,63}$")
_REPORT_MAX_AGE = timedelta(days=7)
_REPORT_FUTURE_SKEW = timedelta(hours=1)


def _err(status: int, error: str, message: str, **extra):
    body = {"error": error, "message": message}
    body.update(extra)
    return JSONResponse(status_code=status, content=body)


def _parse_at(raw: str | None, now: datetime):
    """(at_dt, error_response). Default: now (Chicago)."""
    if raw is None:
        return now.astimezone(CHICAGO_TZ), None
    text = raw.strip()
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    try:
        at_dt = datetime.fromisoformat(text)
    except ValueError:
        return None, _err(400, "invalid_parameters",
                          f"at is not a parseable ISO-8601 timestamp: "
                          f"{raw!r}")
    if at_dt.tzinfo is None:
        return None, _err(400, "invalid_parameters",
                          "at must be timezone-aware (include an offset "
                          "or end in Z); naive timestamps are rejected.")
    if at_dt > now + timedelta(hours=24):
        return None, _err(400, "invalid_parameters",
                          "at must not be more than 24 h in the future.")
    return at_dt, None


def _parse_point(lat, lon):
    """(lat_f, lon_f, error). Both absent -> Loop default; one
    absent -> 400 (a half-point is a client bug, not a default)."""
    if lat is None and lon is None:
        return CHICAGO_LAT, CHICAGO_LON, None
    if lat is None or lon is None:
        return None, None, _err(
            400, "invalid_parameters",
            "lat and lon must be given together (or neither, for "
            "the Chicago Loop default).")
    try:
        lat_f, lon_f = float(lat), float(lon)
    except (TypeError, ValueError):
        return None, None, _err(400, "invalid_parameters",
                                "lat and lon must be numbers.")
    if not -90.0 <= lat_f <= 90.0:
        return None, None, _err(400, "invalid_parameters",
                                f"lat out of range (-90..90): {lat_f}")
    if not -180.0 <= lon_f <= 180.0:
        return None, None, _err(400, "invalid_parameters",
                                f"lon out of range (-180..180): {lon_f}")
    return lat_f, lon_f, None


def _parse_radius(raw, default=2000):
    if raw is None:
        return default, None
    try:
        value = int(raw)
    except (TypeError, ValueError):
        return None, _err(400, "invalid_parameters",
                          f"radius_m must be an integer, got {raw!r}")
    if not 100 <= value <= 20000:
        return None, _err(400, "invalid_parameters",
                          f"radius_m must be 100..20000, got {value}")
    return value, None


# ---------------------------------------------------------------------------
# GET /live/conditions
# ---------------------------------------------------------------------------


def _weather_section(now: datetime) -> dict:
    """Open-Meteo current + forecast via the existing providers.
    Stale/errored values are dropped to None, never served as live
    (same rule as /live/risk)."""
    signals = collect_live_signals(
        ["open-meteo-current", "open-meteo-forecast"])
    current = signals.get("open-meteo-current")
    forecast = signals.get("open-meteo-forecast")

    def fresh(sig) -> bool:
        return sig is not None and not sig.error and not is_stale(sig, now)

    section = {
        "source": "open-meteo",
        "status": "ok" if (fresh(current) or fresh(forecast))
        else "unavailable",
        "stale": not (fresh(current) or fresh(forecast)),
        "current": None,
        "forecast_next_hours": [],
        "signals": {},
    }
    for name, sig in (("open-meteo-current", current),
                      ("open-meteo-forecast", forecast)):
        if sig is None:
            section["signals"][name] = {"status": "missing"}
        else:
            section["signals"][name] = {
                "fetched_at": sig.fetched_at.isoformat(),
                "as_of": sig.as_of.isoformat(),
                "stale": bool(sig.error) or is_stale(sig, now),
                "error": sig.error,
                "max_age_seconds": sig.max_age_seconds,
            }
    if fresh(current):
        section["current"] = {
            **current.values,
            "as_of": current.as_of.isoformat(),
            "fetched_at": current.fetched_at.isoformat(),
        }
    if fresh(forecast):
        values = forecast.values or {}
        hours = values.get("hours") or []
        temps = values.get("temperature_c") or []
        probs = values.get("precipitation_probability_pct") or []
        precips = values.get("precipitation_mm") or []
        section["forecast_next_hours"] = [
            {"hour": hours[i],
             "temperature_c": temps[i] if i < len(temps) else None,
             "precipitation_probability_pct":
                 probs[i] if i < len(probs) else None,
             "precipitation_mm": precips[i] if i < len(precips) else None}
            for i in range(min(6, len(hours)))
        ]
    return section


@router.get("/live/conditions",
            summary="Live conditions bundle (audit-only)")
def live_conditions(lat: str | None = Query(None),
                    lon: str | None = Query(None),
                    at: str | None = Query(None),
                    radius_m: str | None = Query(None)):
    """Weather + TomTom traffic/incidents/construction (key-gated) +
    events + closures + CTA + school-zone hours near a point.

    ``at`` (default now) drives the calendar sections (school zone,
    events, closures); weather/traffic/CTA always describe fetch
    time — ``generated_at`` vs ``at`` makes that explicit.
    """
    now = datetime.now(UTC)
    lat_f, lon_f, err = _parse_point(lat, lon)
    if err is not None:
        return err
    radius, err = _parse_radius(radius_m)
    if err is not None:
        return err
    at_dt, err = _parse_at(at, now)
    if err is not None:
        return err

    snapshot = load_camera_snapshot()
    cameras = snapshot["cameras"]
    cam_fresh = feed_freshness(snapshot["fetched_at"], now,
                               WEEKLY_FEED_STALE_S)
    try:
        reports = get_store().camera_reports_aggregate(
            since_utc=(now - _REPORT_MAX_AGE).isoformat(),
            threshold=REPORT_THRESHOLD, limit=20)
    except Exception:  # noqa: BLE001 - context section, never fatal
        reports = {"threshold": REPORT_THRESHOLD, "approved": [],
                   "approved_cell_count": 0,
                   "suppressed_pending_cells": 0}
    try:
        cta = alerts_summary()
    except Exception:  # noqa: BLE001
        cta = {"active_count": 0, "sample": [],
               "note": "audit-only context; not applied to risk"}

    return {
        "generated_at": now.isoformat(),
        "at": at_dt.isoformat(),
        "location": {"latitude": lat_f, "longitude": lon_f,
                     "radius_m": radius,
                     "defaulted_to_loop": lat is None},
        "adjustment_applied": False,
        "audit_only": True,
        "note": "Context only — none of these sections changes "
                "risk serving (adjustment_applied stays false). "
                "Weather/traffic/CTA describe generated_at; "
                "school-zone/events/closures describe at.",
        "weather": _weather_section(now),
        "traffic": tomtom_conditions(lat_f, lon_f, radius, now=now),
        "events": events_section(at_dt, lat_f, lon_f, radius, now),
        "closures": closures_section(at_dt, lat_f, lon_f, radius, now),
        "cta_alerts": {**cta, "freshness": "unknown (cached up to "
                        "15 min by cta_alerts; no fetched_at exposed)"},
        "school_zone": {
            **school_zone_status(at_dt),
            "nearby_speed_cameras": nearby_cameras(
                cameras, lat_f, lon_f, radius,
                camera_type="speed", limit=5),
            "camera_snapshot": cam_fresh,
        },
        "cameras_nearby": {
            "source": snapshot["source"],
            **cam_fresh,
            "red_light": nearby_cameras(cameras, lat_f, lon_f, radius,
                                        camera_type="red_light",
                                        limit=5),
            "speed": nearby_cameras(cameras, lat_f, lon_f, radius,
                                    camera_type="speed", limit=5),
        },
        "camera_reports": {
            **reports,
            "window_days": 7,
            "note": "Approved aggregates only (>=3 deduped reports "
                    "per camera+type); pending cells suppressed.",
        },
    }


# ---------------------------------------------------------------------------
# GET /live/cameras/status — portal feed diff with auto-refresh
# ---------------------------------------------------------------------------

_status_lock = threading.Lock()
_status_state: dict = {}


def _refresh_min_interval_s() -> int:
    try:
        return max(0, int(os.environ.get(
            "REDUNATOR_CAMERA_REFRESH_MIN_INTERVAL_S", "3600")))
    except ValueError:
        return 3600


def _auto_refresh_enabled() -> bool:
    return os.environ.get(
        "REDUNATOR_CAMERA_AUTO_REFRESH", "1").strip().lower() \
        not in ("0", "false", "no", "off", "")


def _status_state_locked(now: datetime) -> dict:
    """Current camera-feed state, seeded/updated from the on-disk
    snapshot whenever the file is newer than what we hold (the
    weekly cron may have landed a fresher snapshot)."""
    snapshot = load_camera_snapshot()
    held_at = _status_state.get("fetched_at")
    snap_at = snapshot["fetched_at"]
    if not _status_state or (snap_at is not None
                             and (held_at is None or snap_at > held_at)):
        _status_state.clear()
        _status_state.update({
            "cameras": snapshot["cameras"],
            "fetched_at": snap_at,
            "source": snapshot["source"],
            "changes": snapshot["changes"],
            "changes_source": "data/camera_changes.json",
            "changes_checked_at": snapshot["changes_checked_at"],
            "last_refresh_attempt": None,
            "last_refresh_error": None,
        })
    return _status_state


def reset_camera_status_state() -> None:
    """Test helper: forget the in-memory refresh state."""
    with _status_lock:
        _status_state.clear()


@router.get("/live/cameras/status",
            summary="Camera feed status + new/removed/moved diff")
def camera_status(refresh: str | None = Query(None),
                  camera_type: str | None = Query(None),
                  status: str | None = Query(None),
                  limit: str | None = Query(None),
                  offset: str | None = Query(None)):
    """New/removed/moved/changed cameras vs the previous portal
    snapshot, with cache + stale honesty.

    Auto-update: when the held snapshot is stale (>8 days, one
    missed weekly refresh) or ``refresh=true``, the portal datasets
    are re-fetched (at most once per min-interval) and diffed in
    memory. Failure keeps the last snapshot and reports
    ``refresh.error`` — stale data is labelled stale, never
    presented as current. Per-camera ``status`` is
    presence-derived (listed / new / moved /
    recent_go_live_warning_proxy); the portal carries no
    operational status, so this never claims a camera is working.
    """
    now = datetime.now(UTC)
    if camera_type is not None and camera_type not in (
            "red_light", "speed"):
        return _err(400, "invalid_parameters",
                    "camera_type must be red_light or speed, got "
                    f"{camera_type!r}")
    valid_status = ("listed", "new", "moved",
                    "recent_go_live_warning_proxy", "removed")
    if status is not None and status not in valid_status:
        return _err(400, "invalid_parameters",
                    f"status must be one of {list(valid_status)}, "
                    f"got {status!r}")
    try:
        limit_i = int(limit) if limit is not None else 100
        offset_i = int(offset) if offset is not None else 0
    except (TypeError, ValueError):
        return _err(400, "invalid_parameters",
                    "limit and offset must be integers.")
    if not 1 <= limit_i <= 1000 or offset_i < 0:
        return _err(400, "invalid_parameters",
                    "limit must be 1..1000 and offset >= 0.")
    refresh_requested = str(refresh or "").strip().lower() in (
        "1", "true", "yes", "on")

    with _status_lock:
        state = _status_state_locked(now)
        fresh = feed_freshness(state["fetched_at"], now,
                               WEEKLY_FEED_STALE_S)
        stale = fresh["stale"] or not state["cameras"]
        want_refresh = refresh_requested or (
            stale and _auto_refresh_enabled())
        refresh_info = {"requested": refresh_requested,
                        "auto": bool(stale and not refresh_requested),
                        "performed": False, "skipped_reason": None,
                        "error": state.get("last_refresh_error")}
        if want_refresh:
            last = state.get("last_refresh_attempt")
            interval = _refresh_min_interval_s()
            if last is not None and time.monotonic() - last < interval:
                refresh_info["skipped_reason"] = (
                    f"refreshed within the last {interval}s "
                    "(REDUNATOR_CAMERA_REFRESH_MIN_INTERVAL_S)")
            else:
                state["last_refresh_attempt"] = time.monotonic()
                try:
                    live = fetch_live_cameras()
                    if not live:
                        raise RuntimeError("portal returned zero cameras")
                except Exception as e:  # noqa: BLE001 - type only
                    state["last_refresh_error"] = (
                        f"portal fetch failed ({type(e).__name__})")
                    refresh_info["error"] = state["last_refresh_error"]
                else:
                    changes = (diff_camera_feeds(state["cameras"], live)
                               if state["cameras"] else
                               {"new": [], "removed": [], "moved": [],
                                "changed": []})
                    state.update({
                        "cameras": live, "fetched_at": now,
                        "changes": changes,
                        "changes_source": "live portal refresh "
                                          "(in-memory diff vs held "
                                          "snapshot)",
                        "changes_checked_at": now,
                        "last_refresh_error": None,
                    })
                    refresh_info["performed"] = True
                    refresh_info["error"] = None
        elif stale and not _auto_refresh_enabled():
            refresh_info["skipped_reason"] = (
                "auto-refresh disabled "
                "(REDUNATOR_CAMERA_AUTO_REFRESH=0)")

        cameras = state["cameras"]
        changes = state["changes"]
        fresh = feed_freshness(state["fetched_at"], now,
                               WEEKLY_FEED_STALE_S)
        new_keys = {c.get("key") for c in changes.get("new") or []}
        moved_keys = {c.get("key") for c in changes.get("moved") or []}
        labelled = []
        for cam in cameras:
            if camera_type and cam.get("type") != camera_type:
                continue
            label = camera_status_label(cam, new_keys=new_keys,
                                        moved_keys=moved_keys)
            if status and label != status:
                continue
            labelled.append({**cam, "status": label})
        labelled.sort(key=lambda c: c.get("key") or "")
        removed = [{**c, "status": "removed"}
                   for c in (changes.get("removed") or [])
                   if not camera_type or c.get("type") == camera_type]
        if status == "removed":
            page_source = removed
        elif status:
            page_source = labelled
        else:
            page_source = labelled
        page = page_source[offset_i:offset_i + limit_i]
        changed = changes.get("changed")
        return {
            "generated_at": now.isoformat(),
            "source": state["source"],
            **fresh,
            "stale": fresh["stale"] or not cameras,
            "refresh": refresh_info,
            "cache": {
                "held_in_memory": True,
                "min_refresh_interval_s": _refresh_min_interval_s(),
                "auto_refresh_enabled": _auto_refresh_enabled(),
                "note": "endpoint refresh diffs in memory only; "
                        "data/cameras_snapshot.json is written by "
                        "the weekly scripts/fetch_cameras.py cron",
            },
            "counts": {
                "total": len(cameras),
                "red_light": sum(c.get("type") == "red_light"
                                 for c in cameras),
                "speed": sum(c.get("type") == "speed"
                             for c in cameras),
                "new": len(changes.get("new") or []),
                "removed": len(changes.get("removed") or []),
                "moved": len(changes.get("moved") or []),
                "changed": (len(changed) if changed is not None
                            else None),
                "recent_go_live": sum(
                    bool(c.get("recent_go_live")) for c in cameras),
            },
            "changes": {
                "source": state["changes_source"],
                "checked_at": (state["changes_checked_at"].isoformat()
                               if state.get("changes_checked_at")
                               else None),
                "new": (changes.get("new") or [])[:100],
                "removed": removed[:100],
                "moved": (changes.get("moved") or [])[:100],
                "changed": (changed[:100] if changed is not None
                            else None),
                "changed_note": (None if changed is not None else
                                 "not recorded by the on-disk changes "
                                 "file; run a refresh to compute it"),
            },
            "cameras": page,
            "cameras_total_matching": len(page_source),
            "limit": limit_i,
            "offset": offset_i,
            "status_note": "status is presence-derived from the "
                           "portal location lists (listed/new/moved/"
                           "removed/recent go-live warning proxy); "
                           "the portal has no operational/flashing "
                           "status field",
            "adjustment_applied": False,
        }


# ---------------------------------------------------------------------------
# User camera reports (moderated, aggregate-only, privacy-safe)
# ---------------------------------------------------------------------------

_report_throttle_lock = threading.Lock()
_report_throttle_hits: dict[str, deque[float]] = {}


def _reports_per_hour() -> int:
    try:
        return max(1, int(os.environ.get(
            "REDUNATOR_CAMERA_REPORTS_PER_HOUR", "10")))
    except ValueError:
        return 10


def _client_ip(request: Request) -> str:
    forwarded = request.headers.get("x-forwarded-for", "")
    if forwarded:
        return forwarded.split(",")[0].strip() or "unknown"
    return request.client.host if request.client else "unknown"


def _report_throttle_check(ip: str) -> tuple[bool, int]:
    """In-memory only; the IP is never stored with a report."""
    now = time.monotonic()
    limit = _reports_per_hour()
    with _report_throttle_lock:
        queue = _report_throttle_hits.setdefault(ip, deque())
        while queue and queue[0] <= now - 3600:
            queue.popleft()
        if len(queue) >= limit:
            return False, max(1, int(3600 - (now - queue[0])) + 1)
        queue.append(now)
        return True, 0


def reset_report_throttle() -> None:
    """Test helper."""
    with _report_throttle_lock:
        _report_throttle_hits.clear()


def _known_camera(camera_id: str) -> bool:
    snapshot = load_camera_snapshot()
    wanted = camera_id.strip().lower()
    for cam in snapshot["cameras"]:
        if wanted in {(cam.get("key") or "").lower(),
                      (cam.get("location_id") or "").lower(),
                      (cam.get("name") or "").lower()}:
            return True
    return False


@router.post("/live/cameras/reports", status_code=201,
             summary="Report a camera flashing/out/new/removed")
def create_camera_report(request: Request, payload: dict = Body(...)):
    """Store one camera report: camera + type + observed time only.

    Any extra field is a 400 (allowlist), so identity/location/notes
    cannot be stored even from a buggy client. The report starts
    ``pending`` and its camera+type cell is published in the
    aggregate only at >=3 deduped reports in 7 days
    (``approved``). Unknown camera ids are accepted — a "new"
    camera is by definition not in the snapshot yet — and flagged
    ``known_camera: false``.
    """
    extra = set(payload) - _REPORT_FIELDS
    if extra:
        return _err(400, "invalid_parameters",
                    f"Unexpected field(s): {sorted(extra)}. A camera "
                    "report is camera_id + report_type + observed_at "
                    "only — no personal data is accepted or stored.")
    camera_id = payload.get("camera_id")
    if camera_id is not None:
        camera_id = str(camera_id).strip()
    if not camera_id or not _CAMERA_ID_RE.match(camera_id):
        return _err(400, "invalid_parameters",
                    "camera_id is required (portal camera id, e.g. "
                    "1413 or CHI230).")
    report_type = str(payload.get("report_type", "")).strip().lower()
    if report_type not in REPORT_TYPES:
        return _err(400, "invalid_parameters",
                    f"report_type must be one of {list(REPORT_TYPES)}, "
                    f"got {payload.get('report_type')!r}.")
    raw_time = payload.get("observed_at")
    if not raw_time or not isinstance(raw_time, str):
        return _err(400, "invalid_parameters",
                    "observed_at is required (ISO-8601 with UTC "
                    "offset, e.g. 2026-12-28T14:30:00-06:00).")
    try:
        observed = datetime.fromisoformat(
            raw_time.strip().replace("Z", "+00:00"))
    except ValueError:
        return _err(400, "invalid_parameters",
                    f"observed_at is not parseable ISO-8601: "
                    f"{raw_time!r}")
    if observed.tzinfo is None:
        return _err(400, "invalid_parameters",
                    "observed_at must carry a UTC offset so the "
                    "local hour is unambiguous.")
    now = datetime.now(timezone.utc)
    if observed > now + _REPORT_FUTURE_SKEW:
        return _err(400, "invalid_parameters",
                    "observed_at is in the future.")
    if observed < now - _REPORT_MAX_AGE:
        return _err(400, "invalid_parameters",
                    "observed_at is more than 7 days ago; camera "
                    "status reports must be current.")

    allowed, retry_after = _report_throttle_check(_client_ip(request))
    if not allowed:
        resp = _err(429, "rate_limited",
                    f"Too many camera reports from this client "
                    f"({_reports_per_hour()}/hour). Retry after "
                    f"{retry_after}s.")
        resp.headers["Retry-After"] = str(retry_after)
        return resp

    observed_utc = observed.astimezone(timezone.utc)
    record, created = get_store().create_camera_report(
        camera_id=camera_id,
        report_type=report_type,
        observed_at=observed.isoformat(),
        observed_at_utc=observed_utc.isoformat(),
        observed_hour=observed.astimezone(CHICAGO_TZ).hour,
        threshold=REPORT_THRESHOLD,
        cell_since_utc=(now - _REPORT_MAX_AGE).isoformat(),
    )
    body = {
        "id": record["id"],
        "camera_id": record["camera_id"],
        "report_type": record["report_type"],
        "observed_at": record["observed_at"],
        "moderation_status": record["moderation_status"],
        "aggregate_published":
            record["moderation_status"] == "approved",
        "cell_report_count": record["cell_report_count"],
        "threshold": REPORT_THRESHOLD,
        "known_camera": _known_camera(record["camera_id"]),
        "deduped": not created,
        "privacy": "camera + type + observed time only; no "
                   "identity, device, or IP stored",
    }
    return JSONResponse(status_code=201 if created else 200,
                        content=body)


@router.get("/live/cameras/reports",
            summary="Approved camera-report aggregates only")
@router.get("/live/cameras/reports/aggregate",
            summary="Approved camera-report aggregates only")
def camera_reports_aggregate(
        camera_id: str | None = Query(default=None),
        report_type: str | None = Query(default=None),
        window_hours: str | None = Query(default=None)):
    """Aggregate-only read: camera+type cells with >=3 deduped
    reports in the window (default 7 days). Pending cells are
    suppressed entirely. No individual report is ever returned."""
    if report_type is not None:
        report_type = report_type.strip().lower()
        if report_type not in REPORT_TYPES:
            return _err(400, "invalid_parameters",
                        f"report_type must be one of "
                        f"{list(REPORT_TYPES)}, got {report_type!r}.")
    try:
        window = int(window_hours) if window_hours is not None else 168
    except (TypeError, ValueError):
        return _err(400, "invalid_parameters",
                    "window_hours must be an integer.")
    if not 1 <= window <= 720:
        return _err(400, "invalid_parameters",
                    "window_hours must be 1..720.")
    now = datetime.now(timezone.utc)
    result = get_store().camera_reports_aggregate(
        camera_id=camera_id.strip() if camera_id else None,
        report_type=report_type,
        since_utc=(now - timedelta(hours=window)).isoformat(),
        threshold=REPORT_THRESHOLD,
    )
    return {
        **result,
        "window_hours": window,
        "generated_at": now.isoformat(),
        "distinct_definition": "distinct observed minutes after "
                               "dedupe, not proven distinct people "
                               "(no identity/IP is stored)",
        "moderation": "pending cells are suppressed; a cell is "
                      "approved/published at >=3 deduped reports "
                      "in the window",
        "privacy": "aggregate only; individual reports are never "
                   "returned and carry no identity",
    }


# ---------------------------------------------------------------------------
# GET /live/hourly_validation/prep — report only, never flips serving
# ---------------------------------------------------------------------------


@router.get("/live/hourly_validation/prep",
            summary="Hourly validation readiness report (no flip)")
def hourly_validation_prep_endpoint():
    """Summarise existing hourly-validation artifacts and what a
    flip decision still needs. Serving is untouched:
    adjustment_applied stays false."""
    report = hourly_validation_prep()
    try:
        store = get_store()
        report["local_signal_counts"] = {
            "ticket_feedback_total":
                store.ticket_feedback_aggregate()["total"],
            "camera_report_approved_cells":
                store.camera_reports_aggregate(
                    threshold=REPORT_THRESHOLD)["approved_cell_count"],
        }
    except Exception:  # noqa: BLE001 - report must not fail on counts
        report["local_signal_counts"] = None
    return report
