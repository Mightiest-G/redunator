#!/usr/bin/env python3
"""Fetch upcoming events at the three big Chicago venues and write
``data/events.json`` for the Redunator events feed (RANKED-GAPS.md
item 3 — Wrigley Field / Soldier Field / United Center exit surges).

Source: Ticketmaster Discovery API via the bundled CLI
(``/opt/hatch/bin/ticketmaster search-events`` — see
``/opt/hatch/connectors/ticketmaster/CONNECTOR.md``). No API key is
printed, logged, or written anywhere by this script; the CLI owns
its own credentials.

Venue coordinates come from the Ticketmaster venue objects
themselves (fetched 2026-12-03), not from memory:

* Wrigley Field   — 41.954102, -87.6605    (venue ZFr9jZe1vk)
* Soldier Field   — 41.86205404, -87.61682143
* United Center   — 41.88124412, -87.67427375

Window: the next ~90 days by default (from the run date). Wrigley
Field has NO events in a Dec–Mar window — that is the MLB offseason,
not a fetch failure; the venue stays in the file with zero events so
the loader still knows its coordinates.

Filtering (all documented, all in code):
* Venue name must match exactly — the keyword search also returns
  other venues' events (e.g. House of Blues, Copernicus Center).
* Status ``cancelled`` / ``rescheduled`` are dropped: a rescheduled
  event's listed date is unreliable, a cancelled one never happens.
  ``offsale`` is KEPT (tickets just aren't on Ticketmaster — e.g.
  the 2027-02-27 Chicago Fire match is a real fixture).
* Stadium tours (name contains "Stadium Tour") are dropped: a few
  dozen people, no exit surge.
* Events with no specific start time (``noSpecificTime`` / missing
  ``localTime`` — e.g. multi-day ticket packages) are dropped: no
  exit hour can be derived from them.
* Deduplicated on Ticketmaster event id.

End times: Ticketmaster almost never carries ``dates.end`` (2 of 79
raw events in the seed run). Where it is missing, the end is
start + a per-type duration assumption and the record is marked
``end_estimated: true``. Durations are coarse, documented guesses
(typical game/show length including stoppages), NOT measured:

    MLB 3.0h · NFL 3.5h · MLS 2.0h · NBA/NHL/NCAA basketball 2.5h
    concerts 3.0h · comedy 2.0h · wrestling 3.0h · rodeo/PBR 3.0h
    family shows (e.g. Disney On Ice) 2.0h · everything else 2.5h

No event dates are invented: every start comes from Ticketmaster;
only the END is estimated, and it says so in the record.

Output schema (``data/events.json``)::

    {
      "source": "Ticketmaster Discovery API ...",
      "window": {"start": "2026-12-03", "end": "2027-03-03"},
      "fetched_at": "2026-12-03T...-06:00",
      "venues": {"Wrigley Field": {"latitude": ..., "longitude": ...,
                                    "ticketmaster_venue_id": ...}, ...},
      "events": [
        {"id": "vv1A7...", "name": "Chicago Bears vs. ...",
         "venue": "Soldier Field", "venue_id": "...",
         "latitude": 41.862..., "longitude": -87.616...,
         "start": "2026-12-06T12:00:00-06:00",
         "end": "2026-12-06T15:30:00-06:00", "end_estimated": true,
         "event_type": "NFL", "status": "onsale",
         "url": "https://www.ticketmaster.com/..."},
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
import subprocess
import sys
from datetime import date, datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

CHICAGO_TZ = ZoneInfo("America/Chicago")
REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = REPO_ROOT / "data" / "events.json"
TICKETMASTER_BIN = "/opt/hatch/bin/ticketmaster"

# Venue registry. Coordinates + ids copied from the Ticketmaster
# venue objects returned by the CLI (2026-12-03); see module docstring.
VENUES = {
    "Wrigley Field": {
        "latitude": 41.954102,
        "longitude": -87.6605,
        "ticketmaster_venue_id": "ZFr9jZe1vk",
    },
    "Soldier Field": {
        "latitude": 41.86205404,
        "longitude": -87.61682143,
        "ticketmaster_venue_id": "KovZpZAF6tIA",
    },
    "United Center": {
        "latitude": 41.88124412,
        "longitude": -87.67427375,
        "ticketmaster_venue_id": "KovZpa2M7e",
    },
}

# Statuses whose listed date cannot be trusted / will not happen.
DROP_STATUSES = {"cancelled", "rescheduled"}

# Small-attendance listings that produce no exit surge.
DROP_NAME_SUBSTRINGS = ("Stadium Tour",)

# Duration assumptions (hours) for events with no Ticketmaster end
# time — see module docstring. Keyed on Ticketmaster classification
# labels at any level (subGenre, genre, segment); the lookup walks
# subGenre -> genre -> segment and takes the first label in this
# table, so a concert labelled subGenre "Electro Pop" still gets the
# "Pop" 3.0h via its genre, and a "Bullriding" show gets "Rodeo".
DURATION_BY_TYPE = {
    "MLB": 3.0,
    "NFL": 3.5,
    "MLS": 2.0,
    "NBA": 2.5,
    "NHL": 2.5,
    "NCAA Basketball": 2.5,
    "NCAA Football": 3.5,
    "Basketball": 2.5,
    "Hockey": 2.5,
    "Rock": 3.0,
    "Pop": 3.0,
    "Hip-Hop/Rap": 3.0,
    "Country": 3.0,
    "R&B": 3.0,
    "Comedy": 2.0,
    "Wrestling": 3.0,
    "Rodeo": 3.0,
    "Bullriding": 3.0,
    "Ice Shows": 2.0,
    "Family": 2.0,
    "Music": 3.0,
    "Arts & Theatre": 2.0,
    "Sports": 2.5,
    "Miscellaneous": 2.5,
}
DEFAULT_DURATION_HOURS = 2.5


def _classification_labels(event: dict) -> list[str]:
    """subGenre, genre, segment labels of the primary classification,
    most specific first."""
    for cls in event.get("classifications") or []:
        if not cls.get("primary"):
            continue
        labels = []
        for key in ("subGenre", "genre", "segment"):
            name = (cls.get(key) or {}).get("name")
            if name and name not in ("Undefined", "Other"):
                labels.append(name)
        return labels
    return []


def _classify(event: dict) -> str:
    """Best Ticketmaster classification label for an event: the most
    specific label (subGenre, else genre, else segment)."""
    labels = _classification_labels(event)
    return labels[0] if labels else "Other"


def _duration_hours(event: dict) -> float:
    """Duration assumption for an event: first classification label
    (subGenre -> genre -> segment) present in DURATION_BY_TYPE."""
    for label in _classification_labels(event):
        if label in DURATION_BY_TYPE:
            return DURATION_BY_TYPE[label]
    return DEFAULT_DURATION_HOURS


def _parse_start(event: dict):
    """(start_datetime, usable) for a Ticketmaster event.

    Unusable when there is no specific start time — a date-only or
    multi-day package has no exit hour to derive.
    """
    start = event.get("dates", {}).get("start") or {}
    if start.get("noSpecificTime") or start.get("dateTBA") \
            or start.get("dateTBD"):
        return None, False
    local_date = start.get("localDate")
    local_time = start.get("localTime")
    if not local_date or not local_time:
        return None, False
    try:
        dt = datetime.strptime(f"{local_date} {local_time}",
                               "%Y-%m-%d %H:%M:%S")
    except ValueError:
        try:
            dt = datetime.strptime(f"{local_date} {local_time}",
                                   "%Y-%m-%d %H:%M")
        except ValueError:
            return None, False
    return dt.replace(tzinfo=CHICAGO_TZ), True


def _parse_end(event: dict, start_dt: datetime, duration_h: float):
    """(end_datetime, end_estimated). Prefers Ticketmaster's own
    ``dates.end``; otherwise start + the duration assumption."""
    end = event.get("dates", {}).get("end") or {}
    if end.get("localDate"):
        try:
            end_dt = datetime.strptime(end["localDate"], "%Y-%m-%d")
            if end.get("localTime"):
                end_dt = datetime.strptime(
                    f"{end['localDate']} {end['localTime']}",
                    "%Y-%m-%d %H:%M:%S")
            end_dt = end_dt.replace(tzinfo=CHICAGO_TZ)
            if end_dt > start_dt:
                return end_dt, False
        except ValueError:
            pass
    return start_dt + timedelta(hours=duration_h), True


def fetch_venue_events(venue_name: str, start_date: str,
                       end_date: str) -> list[dict]:
    """Raw Ticketmaster events for one venue keyword search.

    Two sources, same payload shape (``{"_embedded": {"events": [...]}}``):
    * Default: the bundled CLI (``/opt/hatch/bin/ticketmaster``), which
      owns its own credentials — the local path.
    * When ``TICKETMASTER_API_KEY`` is set in the environment: the
      Discovery API directly (``app.ticketmaster.com``) — the path the
      scheduled GitHub Actions refresh uses, since the CLI does not
      exist on a runner. The key is read from the environment only;
      it is never printed, logged, or written anywhere.
    A 429 (quota exhausted) raises RuntimeError with the status, and
    the caller writes nothing — a failed fetch never clobbers the
    previous events.json.
    """
    if os.environ.get("TICKETMASTER_API_KEY"):
        return _fetch_direct(venue_name, start_date, end_date)
    cmd = [TICKETMASTER_BIN, "search-events",
           "--keyword", venue_name, "--city", "Chicago",
           "--start-date", start_date, "--end-date", end_date,
           "--size", "200", "--sort", "date,asc"]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    if proc.returncode != 0:
        raise RuntimeError(
            f"ticketmaster search-events failed for {venue_name!r}: "
            f"{proc.stderr.strip()[:300]}")
    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError as e:
        raise RuntimeError(
            f"ticketmaster returned unparseable JSON for {venue_name!r}: {e}")
    if payload.get("ok") is False:
        raise RuntimeError(
            f"ticketmaster error for {venue_name!r}: "
            f"{payload.get('error')}")
    return payload.get("_embedded", {}).get("events", []) or []


def _fetch_direct(venue_name: str, start_date: str,
                 end_date: str) -> list[dict]:
    """Discovery API call for one venue (Actions-refresh path)."""
    import requests

    url = "https://app.ticketmaster.com/discovery/v2/events.json"
    params = {
        "apikey": os.environ["TICKETMASTER_API_KEY"],
        "keyword": venue_name,
        "city": "Chicago",
        "startDateTime": f"{start_date}T00:00:00Z",
        "endDateTime": f"{end_date}T23:59:59Z",
        "size": 200,
        "sort": "date,asc",
    }
    try:
        r = requests.get(url, params=params, timeout=60)
    except Exception as e:  # noqa: BLE001 - surfaced, never logged
        raise RuntimeError(
            f"ticketmaster direct fetch failed for {venue_name!r}: "
            f"{type(e).__name__}: {e}")
    if r.status_code == 429:
        raise RuntimeError(
            f"ticketmaster direct fetch for {venue_name!r}: HTTP 429 "
            f"(API quota exhausted — retry after the quota resets; "
            f"the previous events.json is left untouched)")
    if r.status_code != 200:
        raise RuntimeError(
            f"ticketmaster direct fetch for {venue_name!r}: "
            f"HTTP {r.status_code}: {r.text[:300]}")
    try:
        payload = r.json()
    except ValueError as e:
        raise RuntimeError(
            f"ticketmaster returned unparseable JSON for {venue_name!r}: {e}")
    return payload.get("_embedded", {}).get("events", []) or []


def normalize_event(event: dict) -> dict | None:
    """Apply the documented filters; return the events.json record
    or None when the event is dropped (with the reason logged)."""
    name = event.get("name") or ""
    ev_id = event.get("id") or ""
    venue = (event.get("_embedded", {}).get("venues") or [{}])[0]
    venue_name = venue.get("name") or ""
    if venue_name not in VENUES:
        print(f"  drop {ev_id} {name!r}: venue {venue_name!r} "
              f"is not one of the three target venues")
        return None
    status = (event.get("dates", {}).get("status") or {}).get("code")
    if status in DROP_STATUSES:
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
    end_dt, end_estimated = _parse_end(
        event, start_dt, _duration_hours(event))
    v = VENUES[venue_name]
    return {
        "id": ev_id,
        "name": name,
        "venue": venue_name,
        "venue_id": venue.get("id") or v["ticketmaster_venue_id"],
        "latitude": float(v["latitude"]),
        "longitude": float(v["longitude"]),
        "start": start_dt.isoformat(),
        "end": end_dt.isoformat(),
        "end_estimated": bool(end_estimated),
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

    events: list[dict] = []
    seen: set[str] = set()
    for venue_name in VENUES:
        print(f"Fetching {venue_name} "
              f"({args.start_date}..{args.end_date}) ...")
        raw = fetch_venue_events(venue_name, args.start_date,
                                 args.end_date)
        kept = 0
        for event in raw:
            rec = normalize_event(event)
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
        "source": "Ticketmaster Discovery API via "
                  "/opt/hatch/bin/ticketmaster search-events",
        "window": {"start": args.start_date, "end": args.end_date},
        "fetched_at": datetime.now(CHICAGO_TZ).isoformat(),
        "venues": {
            name: {"latitude": v["latitude"],
                   "longitude": v["longitude"],
                   "ticketmaster_venue_id": v["ticketmaster_venue_id"]}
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
