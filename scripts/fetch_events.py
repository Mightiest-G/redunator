#!/usr/bin/env python3
"""Fetch upcoming big-crowd Chicago events and write
``data/events.json`` for the Redunator events feed (exit surges near
Wrigley Field / Rate Field / Soldier Field / United Center, plus
large permitted city events).

Multi-source since 2026-12-15 (Gabriel's call: SeatGeek account
pending approval, feed must not depend on it; JamBase rejected —
free tier is non-commercial only, Startup $600/mo, and Redunator
has paid tiers planned):

1. **Home sports schedules** (public, no keys/approvals):
   * Cubs + White Sox — MLB Stats API (statsapi.mlb.com, official).
   * Blackhawks — NHL web API (api-web.nhle.com, official).
   * Bulls, Bears, Fire — ESPN public site API
     (site.api.espn.com; unofficial but openly accessible, no key).
     No official public schedule API exists for NBA/NFL/MLS.
   Home games only, next ~90 days.
2. **Chicago open-data permits** (Socrata, data.cityofchicago.org):
   * ``xgse-8eg7`` Special Events (DCASE) — has location points;
     filtered to large types (Parade/Festival/Athletic/Concert/
     Special Event). NOTE: as of 2026-12-15 this dataset's newest
     row is 2026-06-28 and it was last updated 2026-01-08, so it
     currently contributes zero future events. Kept wired: when
     the city refreshes it, large events flow in automatically.
   * ``pk66-w54g`` Park District Outdoor Event Permits — updated
     daily, but no coordinates/times and mostly small reservations;
     filtered to Approved "Permit - Event 2/3" clusters and named
     large athletic events, geocoded from a small major-park table
     (precision: park centroid, marked in the record).
   Permit rows carry a date but no reliable start time, so start
   is assumed 10:00 and end 16:00 America/Chicago, both marked
   estimated. That is a documented guess, not measured data.
3. **SeatGeek slot (kept)**: runs only when ``SEATGEEK_CLIENT_ID``
   is set; absence/failure never breaks the refresh. When the
   pending account approves, concerts/comedy/family shows at the
   three original venues return via this source. Until then
   concert coverage is thinner — sports + permits only.

Merge: deduplicated across sources on (venue, local date, type
family) — the same home game from SeatGeek and a schedule feed is
one record, richest fields win (SeatGeek url preferred). Sorted by
start. Per-source counts are logged; a dead source degrades
gracefully with a loud log line, never silently empty. If EVERY
source fails, nothing is written and the previous events.json
stands.

End times: sources carry no end time, so end = start + per-type
duration assumption, marked ``end_estimated: true``:
MLB 3.0h · NFL 3.5h · MLS 2.0h · NBA/NHL 2.5h · concerts 3.0h ·
comedy 2.0h · family 2.0h · everything else 2.5h. Coarse guesses,
NOT measured.

Output schema unchanged from the SeatGeek/Ticketmaster versions
(loader ``events.py`` needs no changes), plus a per-event
``source`` field and a top-level ``sources`` count map::

    {"source": "multi-source: ...", "sources": {"mlb": 12, ...},
     "window": {...}, "fetched_at": "...",
     "venues": {"Wrigley Field": {"latitude": ..., ...}, ...},
     "events": [{"id": "mlb-...", "name": "...", "venue": "...",
                  "venue_id": "...", "latitude": ..., "longitude": ...,
                  "start": "...", "end": "...", "end_estimated": true,
                  "event_type": "MLB", "status": "normal",
                  "url": "...", "source": "mlb"}, ...]}

Usage:
    python scripts/fetch_events.py [--start-date YYYY-MM-DD]
                                   [--end-date YYYY-MM-DD]
                                   [--output PATH]
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import date, datetime, time, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

CHICAGO_TZ = ZoneInfo("America/Chicago")
REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = REPO_ROOT / "data" / "events.json"
SEATGEEK_BASE = "https://api.seatgeek.com/2"
CLIENT_ID_ENV = "SEATGEEK_CLIENT_ID"
USER_AGENT = "redunator-events-feed/2.0 (+github.com/Mightiest-G/redunator)"

# Venue registry. First three verified 2026-12-03 (Ticketmaster
# venue objects). Rate Field (White Sox) added 2026-12-15:
# 333 W 35th St, coordinates from OpenStreetMap.
VENUES = {
    "Wrigley Field": {"latitude": 41.954102, "longitude": -87.6605},
    "Rate Field": {"latitude": 41.8299, "longitude": -87.6339},
    "Soldier Field": {"latitude": 41.86205404,
                      "longitude": -87.61682143},
    "United Center": {"latitude": 41.88124412,
                      "longitude": -87.67427375},
    # 2301 S Martin Luther King Jr Dr (added 2026-12-15).
    "McCormick Place": {"latitude": 41.8519, "longitude": -87.6145},
}

DURATION_BY_TYPE = {
    "MLB": 3.0, "NFL": 3.5, "MLS": 2.0, "NBA": 2.5, "NHL": 2.5,
    "NCAA Basketball": 2.5, "NCAA Football": 3.5, "Concert": 3.0,
    "Comedy": 2.0, "Wrestling": 3.0, "Rodeo": 3.0, "Family": 2.0,
    "Theatre": 2.0, "Broadway": 2.5, "Parade": 3.0, "Festival": 6.0,
    "Athletic": 4.0, "Special Event": 4.0, "Convention": 8.0,
}
DEFAULT_DURATION_HOURS = 2.5

# Richest-record preference when the same event arrives twice.
SOURCE_RANK = {"seatgeek": 0, "mlb": 1, "nhl": 1, "espn": 2,
               "mccormick": 2, "city-permits": 3, "park-permits": 4}


def _get_json_url(url: str, timeout: int = 60):
    req = urllib.request.Request(url, headers={
        "User-Agent": USER_AGENT, "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _record(ev_id, name, venue, venue_id, lat, lon, start_dt,
            event_type, source, url="", status="normal",
            end_dt=None, start_estimated=False):
    if end_dt is None:
        end_dt = start_dt + timedelta(
            hours=DURATION_BY_TYPE.get(event_type,
                                       DEFAULT_DURATION_HOURS))
    rec = {
        "id": ev_id, "name": name, "venue": venue,
        "venue_id": str(venue_id), "latitude": float(lat),
        "longitude": float(lon), "start": start_dt.isoformat(),
        "end": end_dt.isoformat(), "end_estimated": True,
        "event_type": event_type, "status": status, "url": url,
        "source": source,
    }
    if start_estimated:
        rec["start_estimated"] = True
    return rec


def _venue_record(ev_id, name, venue, start_dt, event_type, source,
                  url=""):
    v = VENUES[venue]
    return _record(ev_id, name, venue, venue, v["latitude"],
                   v["longitude"], start_dt, event_type, source, url)


def _in_window(dt: datetime, start_d: date, end_d: date) -> bool:
    return start_d <= dt.astimezone(CHICAGO_TZ).date() <= end_d


# ---------------------------------------------------------------- MLB
MLB_TEAMS = {112: ("Chicago Cubs", "Wrigley Field"),
             145: ("Chicago White Sox", "Rate Field")}


def parse_mlb(payload: dict, start_d: date, end_d: date) -> list[dict]:
    out = []
    for day in payload.get("dates", []) or []:
        for g in day.get("games", []) or []:
            home = ((g.get("teams") or {}).get("home") or {})
            home_id = ((home.get("team") or {}).get("id"))
            if home_id not in MLB_TEAMS:
                continue
            status = ((g.get("status") or {})
                      .get("abstractGameState") or "")
            if status not in ("Preview", "Live"):
                continue
            # Spring training (gameType S) is played in Arizona,
            # not at Wrigley/Rate — regular season + postseason
            # only, and the venue must actually be the home park.
            if g.get("gameType") not in ("R", "F", "D", "L", "W"):
                continue
            if ((g.get("venue") or {}).get("name")
                    != MLB_TEAMS[home_id][1]):
                continue
            raw = g.get("gameDate")
            if not raw:
                continue
            start = datetime.fromisoformat(
                raw.replace("Z", "+00:00")).astimezone(CHICAGO_TZ)
            if not _in_window(start, start_d, end_d):
                continue
            away = (((g.get("teams") or {}).get("away") or {})
                    .get("team") or {}).get("name", "TBD")
            home_name, venue = MLB_TEAMS[home_id]
            out.append(_venue_record(
                f"mlb-{g.get('gamePk')}",
                f"{away} at {home_name}", venue, start, "MLB", "mlb",
                url=f"https://www.mlb.com/gameday/{g.get('gamePk')}"))
    return out


def fetch_mlb(start_d: date, end_d: date) -> list[dict]:
    out = []
    for team_id in MLB_TEAMS:
        url = ("https://statsapi.mlb.com/api/v1/schedule?sportId=1"
               f"&teamId={team_id}&startDate={start_d}&endDate={end_d}")
        out.extend(parse_mlb(_get_json_url(url), start_d, end_d))
    return out


# ---------------------------------------------------------------- NHL
def parse_nhl(payload: dict, start_d: date, end_d: date) -> list[dict]:
    out = []
    for g in payload.get("games", []) or []:
        if ((g.get("homeTeam") or {}).get("abbrev")) != "CHI":
            continue
        if g.get("gameState") in ("OFF", "FINAL"):
            continue
        raw = g.get("startTimeUTC")
        if not raw:
            continue
        start = datetime.fromisoformat(
            raw.replace("Z", "+00:00")).astimezone(CHICAGO_TZ)
        if not _in_window(start, start_d, end_d):
            continue
        away = ((g.get("awayTeam") or {}).get("placeName") or {}) \
            .get("default", "TBD")
        out.append(_venue_record(
            f"nhl-{g.get('id')}", f"{away} at Chicago Blackhawks",
            "United Center", start, "NHL", "nhl"))
    return out


def fetch_nhl(start_d: date, end_d: date) -> list[dict]:
    # NHL season key: season starting Oct Y is "Y(Y+1)".
    seasons = set()
    for d in (start_d, end_d):
        y = d.year if d.month >= 7 else d.year - 1
        seasons.add(f"{y}{y + 1}")
    out = []
    for s in sorted(seasons):
        url = f"https://api-web.nhle.com/v1/club-schedule-season/CHI/{s}"
        out.extend(parse_nhl(_get_json_url(url), start_d, end_d))
    return out


# --------------------------------------------------------------- ESPN
# (sport, league, team_id, home venue, label) — Bulls 4, Bears 3,
# Fire 182 (verified against ESPN team lists 2026-12-15).
ESPN_TEAMS = [
    ("basketball", "nba", 4, "United Center", "NBA"),
    ("football", "nfl", 3, "Soldier Field", "NFL"),
    ("soccer", "usa.1", 182, "Soldier Field", "MLS"),
]


def parse_espn(payload: dict, team_id: int, venue: str, label: str,
               start_d: date, end_d: date) -> list[dict]:
    out = []
    for ev in payload.get("events", []) or []:
        if not ev.get("timeValid", True):
            continue
        comps = ev.get("competitions") or []
        if not comps:
            continue
        comp = comps[0]
        home = next((c for c in comp.get("competitors", [])
                     if c.get("homeAway") == "home"), None)
        if not home or str((home.get("team") or {}).get("id")) \
                != str(team_id):
            continue
        state = (((comp.get("status") or {}).get("type") or {})
                 .get("state"))
        if state == "post":
            continue
        raw = ev.get("date")
        if not raw:
            continue
        start = datetime.fromisoformat(
            raw.replace("Z", "+00:00")).astimezone(CHICAGO_TZ)
        if not _in_window(start, start_d, end_d):
            continue
        out.append(_venue_record(
            f"espn-{ev.get('id')}", ev.get("name") or "Home game",
            venue, start, label, "espn"))
    return out


def fetch_espn(start_d: date, end_d: date) -> list[dict]:
    out = []
    for sport, league, team_id, venue, label in ESPN_TEAMS:
        url = (f"https://site.api.espn.com/apis/site/v2/sports/"
               f"{sport}/{league}/teams/{team_id}/schedule")
        out.extend(parse_espn(_get_json_url(url), team_id, venue,
                              label, start_d, end_d))
    return out


# -------------------------------------------------------- city permits
CITY_LARGE_TYPES = {"Parade", "Festival", "Athletic", "Concert",
                    "Special Event"}
# Major-park centroids for park permits (no coordinates in dataset).
PARK_CENTROIDS = {
    "grant": (41.8756, -87.6189), "millennium": (41.8826, -87.6226),
    "lincoln": (41.9254, -87.6465), "jackson": (41.7800, -87.5760),
    "washington": (41.7920, -87.6150), "humboldt": (41.9050, -87.7010),
    "douglass": (41.8630, -87.6960), "garfield": (41.8860, -87.7170),
    "union": (41.8840, -87.6410), "burnham": (41.8560, -87.6080),
    "northerly": (41.8580, -87.6080), "museum campus":
    (41.8660, -87.6070),
}
LARGE_ATHLETIC_HINTS = ("marathon", "triathlon", "half marathon",
                        "10k", "5k run", "bike the drive")


def _permit_times(d: date):
    start = datetime.combine(d, time(10, 0), tzinfo=CHICAGO_TZ)
    end = datetime.combine(d, time(16, 0), tzinfo=CHICAGO_TZ)
    return start, end


def parse_city_permits(rows: list, start_d: date,
                       end_d: date) -> list[dict]:
    out = []
    for r in rows or []:
        if r.get("event_type") not in CITY_LARGE_TYPES:
            continue
        raw = (r.get("date") or "")[:10]
        try:
            d = date.fromisoformat(raw)
        except ValueError:
            continue
        if not (start_d <= d <= end_d):
            continue
        loc = (r.get("location") or {}).get("coordinates")
        if not loc or len(loc) != 2:
            continue  # no coordinates = cannot place a surge
        start, end = _permit_times(d)
        name = (r.get("event_details") or r.get("event_type")
                or "City event").strip()
        out.append(_record(
            f"city-{d.isoformat()}-{abs(hash(name)) % 10**8}",
            name, r.get("venue") or "Chicago (permitted event)",
            "city-permit", loc[1], loc[0], start,
            r["event_type"], "city-permits", end_dt=end,
            start_estimated=True))
    return out


def parse_park_permits(rows: list, start_d: date,
                       end_d: date) -> list[dict]:
    out = []
    for r in rows or []:
        if r.get("permit_status") != "Approved":
            continue
        etype = r.get("event_type") or ""
        desc = (r.get("event_description") or "").strip()
        large = ("Permit - Event 2" in etype
                 or "Permit - Event 3" in etype
                 or any(h in desc.lower()
                        for h in LARGE_ATHLETIC_HINTS))
        if not large:
            continue
        raw = (r.get("reservation_start_date") or "")[:10]
        try:
            d = date.fromisoformat(raw)
        except ValueError:
            continue
        if not (start_d <= d <= end_d):
            continue
        facility = (r.get("park_facility_name") or "")
        centroid = next((v for k, v in PARK_CENTROIDS.items()
                         if k in facility.lower()), None)
        if centroid is None:
            continue  # unknown park = no honest coordinates
        start, end = _permit_times(d)
        out.append(_record(
            f"park-{d.isoformat()}-{abs(hash(desc)) % 10**8}",
            desc or etype, facility or "Chicago park",
            "park-permit", centroid[0], centroid[1], start,
            "Special Event", "park-permits", end_dt=end,
            start_estimated=True))
    return out


def _socrata(dataset: str, where: str) -> list:
    q = urllib.parse.urlencode(
        {"$limit": 5000, "$where": where, "$order": "date ASC"
         if dataset == "xgse-8eg7" else "reservation_start_date ASC"})
    return _get_json_url(
        f"https://data.cityofchicago.org/resource/{dataset}.json?{q}")


def fetch_city_permits(start_d: date, end_d: date) -> list[dict]:
    rows = _socrata("xgse-8eg7",
                    f"date >= '{start_d}T00:00:00' "
                    f"AND date <= '{end_d}T23:59:59'")
    return parse_city_permits(rows, start_d, end_d)


def fetch_park_permits(start_d: date, end_d: date) -> list[dict]:
    rows = _socrata(
        "pk66-w54g",
        f"reservation_start_date >= '{start_d}T00:00:00' "
        f"AND reservation_start_date <= '{end_d}T23:59:59'")
    return parse_park_permits(rows, start_d, end_d)



# ------------------------------------------------------- McCormick Place
# Public Ungerboeck calendar API behind mccormickplace.com/events
# (verified live 2026-12-15, no key/approval). Multi-day conventions:
# one record per event spanning startDT..endDT; exit surge applies
# on the final day via the loader's active-window check.
def parse_mccormick(payload: list, start_d: date,
                    end_d: date) -> list[dict]:
    out = []
    for ev in payload or []:
        try:
            start = datetime.fromisoformat(
                ev["startDT"]).replace(tzinfo=CHICAGO_TZ)
            end = datetime.fromisoformat(
                ev["endDT"]).replace(tzinfo=CHICAGO_TZ)
        except (KeyError, ValueError, TypeError):
            continue
        if end.date() < start_d or start.date() > end_d:
            continue
        if end <= start:
            end = start + timedelta(hours=8)
        out.append(_venue_record(
            f"mcc-{ev.get('id')}", ev.get("title") or "Convention",
            "McCormick Place", start, "Convention", "mccormick",
            url="https://www.mccormickplace.com/events/"))
        out[-1]["end"] = end.isoformat()
        out[-1]["building"] = ev.get("venue") or ""
    return out


def fetch_mccormick(start_d: date, end_d: date) -> list[dict]:
    url = ("https://mpea-web.ungerboeck.com/calendarWebService/api/"
           f"GetEvents?start={start_d}&end={end_d}")
    return parse_mccormick(_get_json_url(url), start_d, end_d)

# ------------------------------------------------------------- SeatGeek
# Kept from the 2026-12-03 version; runs only with a client id.
KEEP_STATUS = "normal"
DROP_NAME_SUBSTRINGS = ("Stadium Tour",)
TYPE_LABELS = {
    "mlb": "MLB", "nfl": "NFL", "nba": "NBA", "nhl": "NHL",
    "mls": "MLS", "ncaa_basketball": "NCAA Basketball",
    "ncaa_football": "NCAA Football", "concert": "Concert",
    "comedy": "Comedy", "theater": "Theatre",
    "broadway": "Broadway", "family": "Family",
    "wrestling": "Wrestling", "rodeo": "Rodeo",
    "bullriding": "Rodeo",
}


def _seatgeek_get(path: str, params: dict) -> dict:
    url = f"{SEATGEEK_BASE}{path}?{urllib.parse.urlencode(params)}"
    return _get_json_url(url)


def resolve_venue_id(venue_name: str, client_id: str) -> int:
    payload = _seatgeek_get("/venues", {
        "q": venue_name, "client_id": client_id, "per_page": 10})
    for venue in payload.get("venues", []) or []:
        if (venue.get("name") or "").strip().lower() \
                == venue_name.lower():
            return int(venue["id"])
    raise RuntimeError(
        f"seatgeek: venue {venue_name!r} not found by name search")


def _classify(event: dict) -> str:
    slugs = []
    if isinstance(event.get("type"), str) and event["type"]:
        slugs.append(event["type"])
    for perf in event.get("performers") or []:
        t = perf.get("type")
        if isinstance(t, str) and t and t not in slugs:
            slugs.append(t)
    for slug in slugs:
        if slug in TYPE_LABELS:
            return TYPE_LABELS[slug]
    return slugs[0].replace("_", " ").title() if slugs else "Other"


def normalize_seatgeek(event: dict, venue_name: str,
                       venue_id: int) -> dict | None:
    name = event.get("short_title") or event.get("title") or ""
    venue = event.get("venue") or {}
    if (venue.get("name") or "") != venue_name:
        return None
    if (event.get("status") or "normal") != KEEP_STATUS:
        return None
    if any(s in name for s in DROP_NAME_SUBSTRINGS):
        return None
    if event.get("datetime_tbd") or event.get("time_tbd"):
        return None
    raw_utc, raw_local = (event.get("datetime_utc"),
                          event.get("datetime_local"))
    raw = raw_utc or raw_local
    if not raw:
        return None
    try:
        dt = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=(timezone.utc if raw_utc
                                else CHICAGO_TZ))
    start = dt.astimezone(CHICAGO_TZ)
    v = VENUES[venue_name]
    rec = _record(f"sg-{event.get('id')}", name, venue_name,
                  venue_id, v["latitude"], v["longitude"], start,
                  _classify(event), "seatgeek",
                  url=event.get("url") or "")
    return rec


def fetch_seatgeek(start_d: date, end_d: date) -> list[dict]:
    client_id = os.environ.get(CLIENT_ID_ENV)
    if not client_id:
        raise RuntimeError(
            f"{CLIENT_ID_ENV} not set (account pending) — skipping")
    out = []
    for venue_name in ("Wrigley Field", "Soldier Field",
                       "United Center"):
        venue_id = resolve_venue_id(venue_name, client_id)
        page = 1
        while True:
            payload = _seatgeek_get("/events", {
                "venue.id": venue_id,
                "datetime_utc.gte": f"{start_d}T00:00:00Z",
                "datetime_utc.lte": f"{end_d}T23:59:59Z",
                "per_page": 100, "page": page,
                "sort": "datetime_utc.asc", "client_id": client_id})
            batch = payload.get("events", []) or []
            for event in batch:
                rec = normalize_seatgeek(event, venue_name, venue_id)
                if rec:
                    out.append(rec)
            total = (payload.get("meta") or {}).get("total")
            if total is None or len(batch) < 100:
                break
            page += 1
    return out


# ---------------------------------------------------------------- merge
def dedupe(events: list[dict]) -> list[dict]:
    """Same event from two sources = one record, richest wins.

    Key: (venue, local date, type family). Two different concerts
    at one venue on one day would collide — accepted: SeatGeek is
    the only concert source and its own ids differ, but the key
    would still merge them. Guard: only schedule-type events
    (sports/permits) dedupe against each other; SeatGeek records
    dedupe against a schedule record of the same type family, and
    SeatGeek-vs-SeatGeek keeps both unless ids match.
    """
    by_key: dict = {}
    out: list[dict] = []
    for ev in sorted(events,
                     key=lambda e: SOURCE_RANK.get(e["source"], 9)):
        day = ev["start"][:10]
        key = (ev["venue"], day, ev["event_type"])
        existing = by_key.get(key)
        if existing is None:
            by_key[key] = ev
            out.append(ev)
        elif existing["source"] == "seatgeek" \
                and ev["source"] == "seatgeek" \
                and existing["id"] != ev["id"]:
            out.append(ev)  # two real shows, same day
        else:
            print(f"  dedupe: {ev['source']} {ev['name']!r} "
                  f"merged into {existing['source']} record")
    out.sort(key=lambda e: (e["start"], e["venue"]))
    return out


SOURCES = [
    ("mlb", fetch_mlb),
    ("nhl", fetch_nhl),
    ("espn", fetch_espn),
    ("city-permits", fetch_city_permits),
    ("park-permits", fetch_park_permits),
    ("mccormick", fetch_mccormick),
    ("seatgeek", fetch_seatgeek),
]


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    today = date.today()
    ap.add_argument("--start-date", default=today.isoformat())
    ap.add_argument("--end-date",
                    default=(today + timedelta(days=90)).isoformat())
    ap.add_argument("--output", default=str(DEFAULT_OUTPUT))
    args = ap.parse_args(argv)
    start_d = date.fromisoformat(args.start_date)
    end_d = date.fromisoformat(args.end_date)

    all_events: list[dict] = []
    counts: dict[str, int] = {}
    failures = 0
    for name, fn in SOURCES:
        try:
            got = fn(start_d, end_d)
            counts[name] = len(got)
            print(f"source {name}: {len(got)} events")
            if not got:
                print(f"  WARNING: source {name} returned ZERO "
                      f"events in window (offseason/stale data?)")
            all_events.extend(got)
        except Exception as e:  # degrade loudly, never silently
            failures += 1
            counts[name] = 0
            print(f"  ERROR: source {name} FAILED: {e}",
                  file=sys.stderr)
    if failures == len(SOURCES):
        print("ALL sources failed — previous events.json untouched",
              file=sys.stderr)
        return 1

    events = dedupe(all_events)
    out = {
        "source": ("multi-source: MLB Stats API + NHL API + ESPN "
                   "site API + Chicago open-data permits"
                   + (" + SeatGeek" if counts.get("seatgeek")
                      else " (SeatGeek pending, skipped)")),
        "sources": counts,
        "window": {"start": args.start_date, "end": args.end_date},
        "fetched_at": datetime.now(CHICAGO_TZ).isoformat(),
        "venues": {name: {"latitude": v["latitude"],
                          "longitude": v["longitude"]}
                   for name, v in VENUES.items()},
        "events": events,
    }
    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(out, indent=2) + "\n")
    by_venue: dict[str, int] = {}
    for e in events:
        by_venue[e["venue"]] = by_venue.get(e["venue"], 0) + 1
    print(f"Wrote {len(events)} events to {out_path} ({by_venue})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
