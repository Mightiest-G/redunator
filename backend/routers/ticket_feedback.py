"""Redunator — ticket feedback ("I got a ticket", added 2026-12-15).

Drivers report that a camera ticketed them; the reports become
calibration data (which cameras/hours actually produce tickets vs
what the model predicts). Two endpoints:

* ``POST /ticket_feedback`` — store one report.
* ``GET /ticket_feedback/aggregate`` — counts by camera / local
  hour / type, for calibration.

Privacy (the whole design)
--------------------------
A report is **camera + date/time + ticket type, and nothing else**.
The request body is allowlist-validated: any extra field (name,
plate, note, lat/lon, device id, ...) is rejected with 400 rather
than stored, so personal data cannot land in the table even from a
buggy or malicious client. No user/device identity is read from the
request, and the client IP used for the abuse throttle below is
held in process memory only — never written to the database or the
response. (The server's ordinary request log does contain client
IPs, as it does for every endpoint; see docs/privacy-policy.md.)

Auth: like the other public data endpoints, these are open while
``REDUNATOR_AUTH_ENFORCEMENT`` is off and require a valid device
token once Gabriel flips it (backend/auth.py ENFORCED_PATHS). The
token, when presented, is never stored with the report.

Abuse basics
------------
* Payload validation: camera_id shape, ticket_type enum,
  occurred_at must be ISO-8601 WITH a UTC offset (so the local hour
  is unambiguous), not in the future, not older than two years.
* Dedupe: same camera + type + occurred minute (UTC) counts once.
* Per-IP throttle: ``REDUNATOR_TICKET_FEEDBACK_PER_HOUR`` reports
  per hour per client IP (default 10), in-memory sliding window,
  on top of the global 100/min limiter. Behind Cloud Run the
  client IP is the first ``X-Forwarded-For`` hop when present;
  that header is spoofable, so the throttle is a speed bump for
  casual abuse, not a security boundary — the dedupe window and
  aggregate-only reads bound the damage either way.
"""

from __future__ import annotations

import os
import re
import threading
import time
from collections import deque
from datetime import datetime, timedelta, timezone

from fastapi import APIRouter, Body, Query, Request
from fastapi.responses import JSONResponse

from .. import config
from ..storage import get_store

router = APIRouter()

TICKET_TYPES = ("red_light", "speed", "other")
_ALLOWED_FIELDS = {"camera_id", "occurred_at", "ticket_type"}
_CAMERA_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$")
_MAX_AGE = timedelta(days=730)
_FUTURE_SKEW = timedelta(hours=1)

# -- per-IP throttle (in-memory only; IPs are never persisted) -------------
_throttle_lock = threading.Lock()
_throttle_hits: dict[str, deque[float]] = {}


def _per_hour_limit() -> int:
    try:
        return max(1, int(os.environ.get(
            "REDUNATOR_TICKET_FEEDBACK_PER_HOUR", "10")))
    except ValueError:
        return 10


def _client_ip(request: Request) -> str:
    forwarded = request.headers.get("x-forwarded-for", "")
    if forwarded:
        return forwarded.split(",")[0].strip() or "unknown"
    return request.client.host if request.client else "unknown"


def _throttle_check(ip: str) -> tuple[bool, int]:
    """(allowed, retry_after_seconds) for one report from ``ip``."""
    now = time.monotonic()
    limit = _per_hour_limit()
    with _throttle_lock:
        q = _throttle_hits.setdefault(ip, deque())
        while q and q[0] <= now - 3600:
            q.popleft()
        if len(q) >= limit:
            return False, max(1, int(3600 - (now - q[0])) + 1)
        q.append(now)
        return True, 0


def _err(status: int, error: str, message: str):
    return JSONResponse(status_code=status,
                        content={"error": error, "message": message})


# -- known-camera lookup (response annotation only) --------------------------
_known_cameras: set[str] | None = None


def _is_known_camera(camera_id: str) -> bool:
    """True when camera_id is in the profiled camera list. Unknown
    ids are still accepted (new/speed cameras are not all profiled
    yet — calibration can filter), but flagged in the response."""
    global _known_cameras
    if _known_cameras is None:
        try:
            import csv
            with open(config.PROFILES_PATH, newline="") as f:
                _known_cameras = {row["camera_id"].strip()
                                  for row in csv.DictReader(f)}
        except Exception:
            _known_cameras = set()
    return camera_id in _known_cameras


def _parse_occurred_at(raw) -> tuple[datetime | None, str | None]:
    """Parse occurred_at; require an explicit UTC offset so the
    reported local hour (calibration signal) is unambiguous."""
    if not raw or not isinstance(raw, str):
        return None, ("occurred_at is required (ISO-8601 with UTC "
                      "offset, e.g. 2026-12-15T14:30:00-06:00).")
    try:
        dt = datetime.fromisoformat(raw.strip().replace("Z", "+00:00"))
    except ValueError:
        return None, f"occurred_at is not parseable ISO-8601: {raw!r}"
    if dt.tzinfo is None:
        return None, ("occurred_at must carry a UTC offset (e.g. "
                      "2026-12-15T14:30:00-06:00) so the local hour "
                      "is unambiguous.")
    now = datetime.now(timezone.utc)
    if dt > now + _FUTURE_SKEW:
        return None, "occurred_at is in the future."
    if dt < now - _MAX_AGE:
        return None, "occurred_at is more than two years ago."
    return dt, None


@router.post("/ticket_feedback", status_code=201,
             summary="Report a camera ticket (camera/date/time/type only)")
def create_ticket_feedback(request: Request, payload: dict = Body(...)):
    """Store one "I got a ticket" report.

    Body: {"camera_id": "1413",
           "occurred_at": "2026-12-15T14:30:00-06:00",
           "ticket_type": "red_light" | "speed" | "other"}
    No other fields are accepted — anything else is a 400, by
    design, so no personal data can be stored. A repeat of the same
    camera+type+minute returns 200 with deduped=true instead of
    double-counting.
    """
    extra = set(payload) - _ALLOWED_FIELDS
    if extra:
        return _err(
            400, "invalid_parameters",
            f"Unexpected field(s): {sorted(extra)}. A ticket report "
            f"is camera_id + occurred_at + ticket_type only — no "
            f"personal data is accepted or stored.")
    camera_id = payload.get("camera_id")
    if camera_id is not None:
        camera_id = str(camera_id).strip()
    if not camera_id or not _CAMERA_ID_RE.match(camera_id):
        return _err(400, "invalid_parameters",
                    "camera_id is required (the camera/intersection "
                    "id from GET /intersections).")
    ticket_type = str(payload.get("ticket_type", "")).strip().lower()
    if ticket_type not in TICKET_TYPES:
        return _err(400, "invalid_parameters",
                    f"ticket_type must be one of {list(TICKET_TYPES)}, "
                    f"got {payload.get('ticket_type')!r}.")
    occurred, err = _parse_occurred_at(payload.get("occurred_at"))
    if err:
        return _err(400, "invalid_parameters", err)

    allowed, retry_after = _throttle_check(_client_ip(request))
    if not allowed:
        resp = _err(429, "rate_limited",
                    f"Too many ticket reports from this client "
                    f"({_per_hour_limit()}/hour). Retry after "
                    f"{retry_after}s.")
        resp.headers["Retry-After"] = str(retry_after)
        return resp

    occurred_utc = occurred.astimezone(timezone.utc)
    rec, created = get_store().create_ticket_feedback(
        camera_id=camera_id,
        ticket_type=ticket_type,
        occurred_at=occurred.isoformat(),
        occurred_at_utc=occurred_utc.isoformat(),
        occurred_hour=occurred.hour,
    )
    body = {
        "id": rec["id"],
        "camera_id": rec["camera_id"],
        "ticket_type": rec["ticket_type"],
        "occurred_at": rec["occurred_at"],
        "known_camera": _is_known_camera(rec["camera_id"]),
        "deduped": not created,
    }
    return JSONResponse(status_code=201 if created else 200,
                        content=body)


@router.get("/ticket_feedback/aggregate",
            summary="Ticket-report counts for calibration")
def ticket_feedback_aggregate(
        camera_id: str | None = Query(default=None),
        ticket_type: str | None = Query(default=None),
        since: str | None = Query(
            default=None,
            description="ISO-8601 lower bound on occurred_at (inclusive)."),
        until: str | None = Query(
            default=None,
            description="ISO-8601 upper bound on occurred_at (exclusive).")):
    """Counts only: total, by_camera, by_hour (local hour as
    reported, 0-23), by_type. Optional filters combine (AND)."""
    if ticket_type is not None:
        ticket_type = ticket_type.strip().lower()
        if ticket_type not in TICKET_TYPES:
            return _err(400, "invalid_parameters",
                        f"ticket_type must be one of "
                        f"{list(TICKET_TYPES)}, got {ticket_type!r}.")
    bounds = {}
    for name, raw in (("since", since), ("until", until)):
        if raw is None:
            bounds[name] = None
            continue
        try:
            dt = datetime.fromisoformat(raw.strip().replace("Z", "+00:00"))
        except ValueError:
            return _err(400, "invalid_parameters",
                        f"{name} is not parseable ISO-8601: {raw!r}")
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        bounds[name] = dt.astimezone(timezone.utc).isoformat()
    return get_store().ticket_feedback_aggregate(
        camera_id=camera_id.strip() if camera_id else None,
        ticket_type=ticket_type,
        since_utc=bounds["since"],
        until_utc=bounds["until"],
    )
