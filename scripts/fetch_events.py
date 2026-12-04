#!/usr/bin/env python3
"""Fetch upcoming events at the three big Chicago venues and write
``data/events.json`` for the Redunator events feed (RANKED-GAPS.md
item 3 — Wrigley Field / Soldier Field / United Center exit surges).

Source: SeatGeek Platform API (``https://api.seatgeek.com/2``).
Free developer account at https://platform.seatgeek.com — sign up
with a name and email (no company needed), copy the Client ID from
the dashboard. Auth is the ``client_id`` query parameter; the key
is read from the ``SEATGEEK_CLIENT_ID`` environment variable only —
never printed, logged, or written anywhere by this script.

(Switched from Ticketmaster 2026-12-03: its developer signup
requires a company and rejects personal email addresses, which
Gabriel does not have. SeatGeek is the equivalent free feed for
the same three venues.)

Venue ids are NOT hardcoded: they are resolved at runtime by name
search (``/2/venues?q=<name>``, exact name match), so no id has to
be looked up or trusted from memory. Venue coordinates are pinned
in VENUES (verified 2026-12-03 from the Ticketmaster venue
objects; the three venues have not moved) and are written into the
file — the loader uses the per-event coordinates, which come from
here.

Window: the next ~90 days by default (from the run date). Wrigley
Field has NO events in a Dec–Mar window — that is the MLB offseason,
not a fetch failure; the venue stays in the file with zero events so
the loader still knows its coordinates.

Filtering (all documented, all in code):
* Venue name must match exactly — a safety check on top of the
  per-venue-id query.
* Only status ``normal`` is kept: ``cancelled`` / ``postponed`` /
  ``rescheduled`` events have an unreliable date or never happen.
* Events with ``datetime_tbd`` / ``time_tbd`` set are dropped: no
  reliable start time, so no exit hour can be derived from them.
* Stadium tours (name contains "Stadium Tour") are dropped: a few
  dozen people, no exit surge.
* Deduplicated on SeatGeek event id (prefixed ``sg-``).

End times: SeatGeek carries no end time, so the end is start + a
per-type duration assumption and the record is marked
``end_estimated: true``. Durations are coarse, documented guesses
(typical game/show length including stoppages), NOT measured:

    MLB 3.0h · NFL 3.5h · MLS 2.0h · NBA/NHL/NCAA basketball 2.5h
    concerts 3.0h · comedy 2.0h · wrestling 3.0h · rodeo/PBR 3.0h
    family shows (e.g. Disney On Ice) 2.0h · everything else 2.5h

No event dates are invented: every start comes from SeatGeek;
only the END is estimated, and it says so in the record.

Output schema (``data/events.json``) — unchanged from the
Ticketmaster version, so the loader (``events.py``) needs no
changes::

    {
      "source": "SeatGeek Platform API (api.seatgeek.com/2)",
      "window": {"start": "2026-12-03", "end": "2027-03-03"},
      "fetched_at": "2026-12-03T...-06:00",
      "venues": {"Wrigley Field": {"latitude": ..., "longitude": ...,
                                    "seatgeek_venue_id": ...}, ...},
      "events": [
        {"id": "sg-123456", "name": "Chicago Bulls vs. ...",
         "venue": "United Center", "venue_id": "52",
         "latitude": 41.881..., "longitude": -87.674...,
         "start": "2026-12-06T12:00:00-06:00",
         "end": "2026-12-06T14:30:00-06:00", "end_estimated": true,
         "event_type": "NBA", "status": "normal",
         "url": "https://seatgeek.com/..."},
        ...
      ]
    }

Usage:
    python scripts/fetch_events.py [--start-date YYYY-MM-DD]
                                   [--end-date YYYY-MM-DD]
                                   [--output PATH]
Re-run to refresh; the loader (events.py) tolerates a stale file
— it just applies surges for whatever events the file holds.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

CHICAGO_TZ = ZoneInfo("America/Chicago")
REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = REPO_ROOT / "data" / "events.json"
SEATGEEK_BASE = "https://api.seatgeek.com/2"
CLIENT_ID_ENV = "SEATGEEK_CLIENT_ID"

# Venue registry. Coordinates verified 2026-12-03 (Ticketmaster
# venue objects); the SeatGeek venue ids are resolved at runtime by
# name search, never hardcoded.
VENUES = {
    "Wrigley Field": {
        "latitude": 41.954102,
        "longitude": -87.6605,
    },
    "Soldier Field": {
        "latitude": 41.86205404,
        "longitude": -87.61682143,
    },
    "United Center": {
        "latitude": 41.88124412,
        "longitude": -87.67427375,
    },
}

# Only events that will actually happen on the listed date are kept.
KEEP_STATUS = "normal"

# Small-attendance listings that produce no exit surge.
DROP_NAME_SUBSTRINGS = ("Stadium Tour",)

# SeatGeek event-type slug -> events.json label. Unknown slugs fall
# back to a title-cased version of the slug.
TYPE_LABELS = {
    "mlb": "MLB",
    "nfl": "NFL",
    "nba": "NBA",
    "nhl": "NHL",
    "mls": "MLS",
    "ncaa_basketball": "NCAA Basketball",
    "ncaa_football": "NCAA Football",
    "concert": "Concert",
    "comedy": "Comedy",
    "theater": "Theatre",
    "broadway": "Broadway",
    "family": "Family",
    "wrestling": "Wrestling",
    "rodeo": "Rodeo",
    "bullriding": "Rodeo",
}

# Duration assumptions (hours) for events with no end time — see
# module docstring. Keyed on the events.json label.
DURATION_BY_TYPE = {
    "MLB": 3.0,
    "NFL": 3.5,
    "MLS": 2.0,
    "NBA": 2.5,
    "NHL": 2.5,
    "NCAA Basketball": 2.5,
    "NCAA Football": 3.5,
    "Concert": 3.0,
    "Comedy": 2.0,
    "Wrestling": 3.0,
    "Rodeo": 3.0,
    "Family": 2.0,
    "Theatre": 2.0,
    "Broadway": 2.5,
}
DEFAULT_DURATION_HOURS = 2.5


def _client_id() -> str:
    """SeatGeek client id, from the environment only."""
    key = os.environ.get(CLIENT_ID_ENV)
    if not key:
        raise RuntimeError(
            f"{CLIENT_ID_ENV} is not set. Sign up free at "
            f"https://platform.seatgeek.com (name + email, no "
            f"company needed), copy the Client ID from the "
            f"dashboard, and set it as a repo secret named "
            f"{CLIENT_ID_ENV} (for the scheduled refresh) or "
            f"export it locally. Nothing is written without it.")
    return key


def _get_json(path: str, params: dict) -> dict:
    """One SeatGeek GET, decoded as JSON.

    A 429 (quota exhausted) or a 401/403 (bad or missing client id)
    raises RuntimeError with the cause, and the caller writes
    nothing — a failed fetch never clobbers the previous events.json.
    """
    query = urllib.parse.urlencode(params)
    url = f"{SEATGEEK_BASE}{path}?{query}"
    req = urllib.request.Request(url, headers={
        "User-Agent": "redunator-events-feed/1.0",
        "Accept": "application/json",
    })
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        if e.code == 429:
            raise RuntimeError(
                f"seatgeek {path}: HTTP 429 (API quota exhausted — "
                f"retry after the quota resets; the previous "
                f"events.json is left untouched)")
        if e.code in (401, 403):
            raise RuntimeError(
                f"seatgeek {path}: HTTP {e.code} (client id rejected "
                f"— check {CLIENT_ID_ENV}; the previous events.json "
                f"is left untouched)")
        raise RuntimeError(
            f"seatgeek {path}: HTTP {e.code}: "
            f"{e.read().decode('utf-8', 'replace')[:300]}")
    except urllib.error.URLError as e:
        raise RuntimeError(
            f"seatgeek {path}: request failed ({e.reason}); the "
            f"previous events.json is left untouched")


def resolve_venue_id(venue_name: str, client_id: str) -> int:
    """SeatGeek venue id for a venue name, by exact name match."""
    payload = _get_json("/venues", {
        "q": venue_name,
        "client_id": client_id,
        "per_page": 10,
    })
    for venue in payload.get("venues", []) or []:
        if (venue.get("name") or "").strip().lower() \
                == venue_name.lower():
            return int(venue["id"])
    raise RuntimeError(
        f"seatgeek: venue {venue_name!r} not found by name search")


def _type_slugs(event: dict) -> list[str]:
    """SeatGeek type slugs for an event, most specific first: the
    event's own type, then its performers' types."""
    slugs = []
    own = event.get("type")
    if isinstance(own, str) and own:
        slugs.append(own)
    for perf in event.get("performers") or []:
        t = perf.get("type")
        if isinstance(t, str) and t and t not in slugs:
            slugs.append(t)
    return slugs


def _classify(event: dict) -> str:
    """Best events.json label for an event: first known type slug,
    else a title-cased version of the first slug, else "Other"."""
    for slug in _type_slugs(event):
        if slug in TYPE_LABELS:
            return TYPE_LABELS[slug]
    slugs = _type_slugs(event)
    if slugs:
        return slugs[0].replace("_", " ").title()
    return "Other"


def _duration_hours(event: dict) -> float:
    """Duration assumption for an event, from its label."""
    return DURATION_BY_TYPE.get(_classify(event),
                                DEFAULT_DURATION_HOURS)


def _parse_start(event: dict):
    """(start_datetime, usable) for a SeatGeek event.

    Unusable when the date/time is to-be-decided or missing — a
    TBD event has no exit hour to derive. Prefers ``datetime_utc``
    (unambiguous); falls back to ``datetime_local`` (venue-local).
    """
    if event.get("datetime_tbd") or event.get("time_tbd"):
        return None, False
    raw_utc = event.get("datetime_utc")
    raw_local = event.get("datetime_local")
    raw = raw_utc or raw_local
    if not raw:
        return None, False
    try:
        dt = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
    except ValueError:
        return None, False
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=(timezone.utc if raw_utc
                                else CHICAGO_TZ))
    return dt.astimezone(CHICAGO_TZ), True


def fetch_venue_events(venue_name: str, start_date: str,
                       end_date: str, client_id: str,
                       venue_id: int) -> list[dict]:
    """Raw SeatGeek events for one venue id, paginated.

    Window is the caller's dates (UTC midnight boundaries, same as
    the old Ticketmaster fetch). Sorted oldest first.
    """
    events: list[dict] = []
    page = 1
    while True:
        payload = _get_json("/events", {
            "venue.id": venue_id,
            "datetime_utc.gte": f"{start_date}T00:00:00Z",
            "datetime_utc.lte": f"{end_date}T23:59:59Z",
            "per_page": 100,
            "page": page,
            "sort": "datetime_utc.asc",
            "client_id": client_id,
        })
        batch = payload.get("events", []) or []
        events.extend(batch)
        total = (payload.get("meta") or {}).get("total")
        if total is None or len(events) >= int(total) \
                or len(batch) < 100:
            break
        page += 1
    return events


def normalize_event(event: dict, venue_name: str,
                    venue_id: int) -> dict | None:
    """Apply the documented filters; return the events.json record
    or None when the event is dropped (with the reason logged)."""
    name = event.get("short_title") or event.get("title") or ""
    ev_id = event.get("id")
    venue = event.get("venue") or {}
    if (venue.get("name") or "") != venue_name:
        print(f"  drop {ev_id} {name!r}: venue "
              f"{venue.get('name')!r} is not {venue_name!r}")
        return None
    status = event.get("status") or "normal"
    if status != KEEP_STATUS:
        print(f"  drop {ev_id} {name!r}: status {status}")
        return None
    if any(s in name for s in DROP_NAME_SUBSTRINGS):
        print(f"  drop {ev_id} {name!r}: small-attendance listing")
        return None
    start_dt, usable = _parse_start(event)
    if not usable:
        print(f"  drop {ev_id} {name!r}: no specific start time")
        return None
    event_type = _classify(event)
    end_dt = start_dt + timedelta(hours=_duration_hours(event))
    v = VENUES[venue_name]
    return {
        "id": f"sg-{ev_id}",
        "name": name,
        "venue": venue_name,
        "venue_id": str(venue_id),
        "latitude": float(v["latitude"]),
        "longitude": float(v["longitude"]),
        "start": start_dt.isoformat(),
        "end": end_dt.isoformat(),
        "end_estimated": True,
        "event_type": event_type,
        "status": status,
        "url": event.get("url") or "",
    }


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    today = date.today()
    ap.add_argument("--start-date", default=today.isoformat(),
                    help="window start YYYY-MM-DD (default: today)")
    ap.add_argument("--end-date",
                    default=(today + timedelta(days=90)).isoformat(),
                    help="window end YYYY-MM-DD (default: today+90d)")
    ap.add_argument("--output", default=str(DEFAULT_OUTPUT),
                    help="output path (default: data/events.json)")
    args = ap.parse_args(argv)

    client_id = _client_id()
    resolved_ids: dict[str, int] = {}
    events: list[dict] = []
    seen: set[str] = set()
    for venue_name in VENUES:
        print(f"Fetching {venue_name} "
              f"({args.start_date}..{args.end_date}) ...")
        venue_id = resolve_venue_id(venue_name, client_id)
        resolved_ids[venue_name] = venue_id
        raw = fetch_venue_events(venue_name, args.start_date,
                                 args.end_date, client_id, venue_id)
        kept = 0
        for event in raw:
            rec = normalize_event(event, venue_name, venue_id)
            if rec is None:
                continue
            if rec["id"] in seen:
                print(f"  drop {rec['id']}: duplicate id")
                continue
            seen.add(rec["id"])
            events.append(rec)
            kept += 1
        print(f"  {len(raw)} raw -> {kept} kept")
    events.sort(key=lambda e: (e["start"], e["venue"]))

    out = {
        "source": "SeatGeek Platform API (api.seatgeek.com/2)",
        "window": {"start": args.start_date, "end": args.end_date},
        "fetched_at": datetime.now(CHICAGO_TZ).isoformat(),
        "venues": {
            name: {"latitude": v["latitude"],
                   "longitude": v["longitude"],
                   "seatgeek_venue_id": resolved_ids[name]}
            for name, v in VENUES.items()
        },
        "events": events,
    }
    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(out, indent=2) + "\n")
    by_venue: dict[str, int] = {}
    for e in events:
        by_venue[e["venue"]] = by_venue.get(e["venue"], 0) + 1
    print(f"Wrote {len(events)} events to {out_path} "
          f"({by_venue or 'none'})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
