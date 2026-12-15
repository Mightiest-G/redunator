#!/usr/bin/env python3
"""Fixture tests for fetch_events parsers/dedupe (no network)."""
import sys
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import fetch_events as fe

S, E = date(2026, 12, 15), date(2027, 3, 15)
fails = []


def check(name, cond, detail=""):
    print(("[PASS] " if cond else "[FAIL] ") + name
          + (f" — {detail}" if detail and not cond else ""))
    if not cond:
        fails.append(name)


mlb = {"dates": [{"games": [
    {"gamePk": 1, "gameDate": "2027-03-01T20:05:00Z",
     "gameType": "R", "venue": {"name": "Wrigley Field"},
     "status": {"abstractGameState": "Preview"},
     "teams": {"home": {"team": {"id": 112}},
               "away": {"team": {"name": "St. Louis Cardinals"}}}},
    {"gamePk": 2, "gameDate": "2027-03-02T20:05:00Z",
     "status": {"abstractGameState": "Preview"},
     "teams": {"home": {"team": {"id": 999}},
               "away": {"team": {"name": "Chicago Cubs"}}}},
    {"gamePk": 3, "gameDate": "2027-03-03T20:05:00Z",
     "gameType": "R", "venue": {"name": "Rate Field"},
     "status": {"abstractGameState": "Final"},
     "teams": {"home": {"team": {"id": 145}},
               "away": {"team": {"name": "Detroit Tigers"}}}},
    {"gamePk": 4, "gameDate": "2027-03-04T20:05:00Z",
     "gameType": "S", "venue": {"name": "Sloan Park"},
     "status": {"abstractGameState": "Preview"},
     "teams": {"home": {"team": {"id": 112}},
               "away": {"team": {"name": "Cincinnati Reds"}}}},
]}]}
got = fe.parse_mlb(mlb, S, E)
check("mlb home-only + status filter", len(got) == 1
      and got[0]["venue"] == "Wrigley Field"
      and got[0]["source"] == "mlb", repr(got))

nhl = {"games": [
    {"id": 10, "startTimeUTC": "2026-12-20T01:00:00Z",
     "gameState": "FUT", "homeTeam": {"abbrev": "CHI"},
     "awayTeam": {"placeName": {"default": "Detroit"}}},
    {"id": 11, "startTimeUTC": "2026-12-21T01:00:00Z",
     "gameState": "FUT", "homeTeam": {"abbrev": "DET"},
     "awayTeam": {"placeName": {"default": "Chicago"}}},
]}
got = fe.parse_nhl(nhl, S, E)
check("nhl home-only", len(got) == 1
      and got[0]["venue"] == "United Center", repr(got))

espn = {"events": [
    {"id": "100", "date": "2026-12-25T18:00Z", "timeValid": True,
     "name": "Green Bay Packers at Chicago Bears",
     "competitions": [{"status": {"type": {"state": "pre"}},
                       "competitors": [
                           {"homeAway": "home",
                            "team": {"id": "3"}},
                           {"homeAway": "away",
                            "team": {"id": "9"}}]}]},
    {"id": "101", "date": "2026-12-28T18:00Z", "timeValid": True,
     "name": "Chicago Bears at Minnesota Vikings",
     "competitions": [{"status": {"type": {"state": "pre"}},
                       "competitors": [
                           {"homeAway": "home",
                            "team": {"id": "16"}},
                           {"homeAway": "away",
                            "team": {"id": "3"}}]}]},
    {"id": "102", "date": "2027-01-03T18:00Z", "timeValid": False,
     "name": "TBD at Chicago Bears",
     "competitions": [{"status": {"type": {"state": "pre"}},
                       "competitors": [
                           {"homeAway": "home",
                            "team": {"id": "3"}}]}]},
]}
got = fe.parse_espn(espn, 3, "Soldier Field", "NFL", S, E)
check("espn home-only + timeValid", len(got) == 1
      and got[0]["event_type"] == "NFL", repr(got))

city = [
    {"date": "2027-03-14T00:00:00.000", "event_type": "Parade",
     "event_details": "St Patricks Day Parade", "venue": "Loop",
     "location": {"coordinates": [-87.6298, 41.8827]}},
    {"date": "2027-03-14T00:00:00.000", "event_type": "Block Party",
     "event_details": "Small BP",
     "location": {"coordinates": [-87.65, 41.9]}},
    {"date": "2027-03-15T00:00:00.000", "event_type": "Festival",
     "event_details": "No Coords Fest"},
]
got = fe.parse_city_permits(city, S, E)
check("city permits large+coords only", len(got) == 1
      and got[0]["start_estimated"] is True, repr(got))

park = [
    {"permit_status": "Approved",
     "event_type": "Permit - Event 3 Cluster 3",
     "event_description": "Big Lakefront Fest",
     "park_facility_name": "Grant Park - Butler Field",
     "reservation_start_date": "2027-02-01T00:00:00.000"},
    {"permit_status": "Tentative",
     "event_type": "Permit - Event 3 Cluster 3",
     "event_description": "Maybe Fest",
     "park_facility_name": "Grant Park",
     "reservation_start_date": "2027-02-02T00:00:00.000"},
    {"permit_status": "Approved",
     "event_type": "Venue Rental - Wedding",
     "event_description": "Wedding",
     "park_facility_name": "Lincoln Park",
     "reservation_start_date": "2027-02-03T00:00:00.000"},
    {"permit_status": "Approved",
     "event_type": "Permit - Event 2 Cluster 1",
     "event_description": "Unknown Park Fest",
     "park_facility_name": "Obscure Park",
     "reservation_start_date": "2027-02-04T00:00:00.000"},
]
got = fe.parse_park_permits(park, S, E)
check("park permits approved+large+known park", len(got) == 1,
      repr(got))

sg = fe.normalize_seatgeek(
    {"id": 55, "title": "Chicago Bulls vs. Miami Heat",
     "type": "nba", "status": "normal",
     "datetime_utc": "2026-12-20T01:00:00",
     "venue": {"name": "United Center"},
     "url": "https://seatgeek.com/x"}, "United Center", 52)
check("seatgeek normalize", sg is not None
      and sg["source"] == "seatgeek" and sg["event_type"] == "NBA")

dup_sched = fe.parse_nhl(nhl, S, E)  # NHL Dec 19 local (01:00Z)
dup_sg = fe.normalize_seatgeek(
    {"id": 56, "title": "Detroit Red Wings at Chicago Blackhawks",
     "type": "nhl", "status": "normal",
     "datetime_utc": "2026-12-20T01:00:00",
     "venue": {"name": "United Center"},
     "url": "https://seatgeek.com/y"}, "United Center", 52)
merged = fe.dedupe(dup_sched + [dup_sg])
check("dedupe same game, seatgeek wins", len(merged) == 1
      and merged[0]["source"] == "seatgeek", repr(merged))

two_shows = [
    fe.normalize_seatgeek(
        {"id": 60 + i, "title": f"Show {i}", "type": "concert",
         "status": "normal", "datetime_utc": "2026-12-20T01:00:00",
         "venue": {"name": "United Center"}, "url": ""},
        "United Center", 52) for i in range(2)]
check("two seatgeek shows same day kept",
      len(fe.dedupe(two_shows)) == 2)

print(f"\n{len(fails)} failures")
sys.exit(1 if fails else 0)
