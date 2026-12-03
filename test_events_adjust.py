#!/usr/bin/env python3
"""Tests for events.py — the Redunator event-exit surge layer (Track 2).

Covers: surge applies within the exit window near a venue; no surge
outside the window or far from a venue; missing / malformed / empty
events file -> factor 1.0, predictions unchanged; multiple events do
not stack; the surge composes with live_adjust.apply_hour_adjustment
(daily total preserved); and the seeded data/events.json behaves as
expected against a real nearby camera.

Run:  python test_events_adjust.py
Exit code 0 = all assertions passed. No network needed.
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import events
from events import (
    CHICAGO_TZ,
    event_surge_detail,
    event_surge_factor,
    events_active_at,
    load_events,
)
from live_adjust import apply_hour_adjustment

# United Center (Ticketmaster venue coords, cf. scripts/fetch_events.py)
UC_LAT, UC_LON = 41.88124412, -87.67427375
# A camera on Madison near the United Center (~200 m away)
NEAR_LAT, NEAR_LON = 41.8805, -87.6745
# Far away: the Loop
FAR_LAT, FAR_LON = 41.8781, -87.6298


def _write_events(tmpdir, records):
    p = Path(tmpdir) / "events.json"
    p.write_text(json.dumps({"events": records}))
    return p


def _rec(ev_id, start, end, lat=UC_LAT, lon=UC_LON,
         venue="United Center", name="Chicago Bulls vs. Test",
         end_estimated=True, event_type="NBA"):
    return {
        "id": ev_id, "name": name, "venue": venue,
        "latitude": lat, "longitude": lon,
        "start": start, "end": end, "end_estimated": end_estimated,
        "event_type": event_type, "status": "onsale",
    }


def main():
    passed = 0

    def check(label, cond, extra=""):
        nonlocal passed
        assert cond, f"{label}: FAILED {extra}"
        passed += 1
        print(f"  ok: {label}")

    with tempfile.TemporaryDirectory() as tmp:
        # One game: 19:00-21:30, exit window 21:30-23:30 (2h default).
        path = _write_events(tmp, [_rec(
            "test1", "2026-12-03T19:00:00-06:00",
            "2026-12-03T21:30:00-06:00")])
        events.clear_cache()

        # 1. surge applies within the window near the venue -----------
        for hour in (21, 22, 23):
            at = datetime(2026, 12, 3, hour, 15, tzinfo=CHICAGO_TZ)
            check(f"surge applies at {hour}:15 near venue",
                  event_surge_factor(NEAR_LAT, NEAR_LON, at, path=path)
                  == 1.10)
        # 2. no surge outside the window ------------------------------
        for hour in (18, 19, 20, 0):
            day = 3 if hour != 0 else 4
            at = datetime(2026, 12, day, hour, 15, tzinfo=CHICAGO_TZ)
            check(f"no surge at {hour}:15 (outside window)",
                  event_surge_factor(NEAR_LAT, NEAR_LON, at, path=path)
                  == 1.0)
        # Hour 0 on the 4th: exit window ended 23:30 on the 3rd.
        at = datetime(2026, 12, 4, 0, 15, tzinfo=CHICAGO_TZ)
        check("no surge at 00:15 after window closes",
              event_surge_factor(NEAR_LAT, NEAR_LON, at, path=path) == 1.0)
        # 3. no surge far from the venue -------------------------------
        at = datetime(2026, 12, 3, 22, 15, tzinfo=CHICAGO_TZ)
        check("no surge far from venue (Loop) in window",
              event_surge_factor(FAR_LAT, FAR_LON, at, path=path) == 1.0)
        # 4. window boundary: event ending exactly on the hour --------
        active = events_active_at(
            datetime(2026, 12, 3, 23, 45, tzinfo=CHICAGO_TZ), path=path)
        check("hour 23 active (window overlaps bucket)",
              len(active) == 1 and active[0]["id"] == "test1")
        active = events_active_at(
            datetime(2026, 12, 4, 0, 5, tzinfo=CHICAGO_TZ), path=path)
        check("hour 0 next day inactive", active == [])
        # 5. multiple simultaneous events do NOT stack -----------------
        path2 = _write_events(tmp, [
            _rec("a", "2026-12-03T19:00:00-06:00",
                 "2026-12-03T21:30:00-06:00"),
            _rec("b", "2026-12-03T18:00:00-06:00",
                 "2026-12-03T21:00:00-06:00",
                 name="Chicago Blackhawks vs. Test", event_type="NHL"),
        ])
        events.clear_cache()
        check("two overlapping events still 1.10, not stacked",
              event_surge_factor(NEAR_LAT, NEAR_LON, at, path=path2)
              == 1.10)
        det = event_surge_detail(NEAR_LAT, NEAR_LON, at, path=path2)
        check("detail lists both matched events",
              det["applied"] is True and len(det["events"]) == 2, det)
        check("detail carries the prior note",
              "UNVALIDATED PRIOR" in det["prior_note"])
        check("detail end_estimated passes through",
              all(e["end_estimated"] for e in det["events"]))
        # 6. missing file -> 1.0 ---------------------------------------
        events.clear_cache()
        missing = Path(tmp) / "nope.json"
        check("missing file -> 1.0",
              event_surge_factor(NEAR_LAT, NEAR_LON, at, path=missing)
              == 1.0)
        check("missing file -> no active events",
              events_active_at(at, path=missing) == [])
        # 7. malformed file -> 1.0 --------------------------------------
        bad = Path(tmp) / "bad.json"
        bad.write_text("{not json")
        events.clear_cache()
        check("malformed file -> 1.0",
              event_surge_factor(NEAR_LAT, NEAR_LON, at, path=bad) == 1.0)
        bad.write_text(json.dumps({"events": "not a list"}))
        events.clear_cache()
        check("wrong-shape file -> 1.0",
              event_surge_factor(NEAR_LAT, NEAR_LON, at, path=bad) == 1.0)
        # 8. empty events list -> 1.0 -----------------------------------
        empty = _write_events(tmp, [])
        events.clear_cache()
        check("empty events list -> 1.0",
              event_surge_factor(NEAR_LAT, NEAR_LON, at, path=empty)
              == 1.0)
        # 9. record missing coordinates/end is skipped, not fatal ------
        partial = _write_events(tmp, [
            {"id": "x", "name": "No coords",
             "start": "2026-12-03T19:00:00-06:00",
             "end": "2026-12-03T21:30:00-06:00"},
            _rec("good", "2026-12-03T19:00:00-06:00",
                 "2026-12-03T21:30:00-06:00"),
        ])
        events.clear_cache()
        loaded = load_events(partial)
        check("record without coords skipped, good record kept",
              [e["id"] for e in loaded] == ["good"], loaded)
        check("surge still applies from the good record",
              event_surge_factor(NEAR_LAT, NEAR_LON, at, path=partial)
              == 1.10)
        # 10. surge composes with the hour adjustment: daily total ----
        # preserved (the live_adjust renormalisation pattern).
        import numpy as np
        hourly = np.array([2.0] * 24)
        f = event_surge_factor(NEAR_LAT, NEAR_LON, at, path=partial)
        adj = apply_hour_adjustment(hourly, 22, f)
        check("surge via apply_hour_adjustment preserves daily total",
              abs(adj.sum() - hourly.sum()) < 1e-9)
        check("surge raises the exit hour only",
              adj[22] > hourly[22] and all(
                  adj[h] < hourly[h] for h in range(24) if h != 22))

    # 11. seeded data/events.json against real cameras ----------------
    events.clear_cache()
    seeded = Path(__file__).resolve().parent / "data" / "events.json"
    assert seeded.exists(), "seeded data/events.json missing — run " \
        "scripts/fetch_events.py first"
    # Bulls vs Cavaliers, 2026-12-03 19:00-21:30 (estimated end).
    # Camera 1911 is on Madison ~600 m from the United Center.
    coords = events.camera_coords("1911")
    assert coords is not None, "camera 1911 has no coordinates"
    at = datetime(2026, 12, 3, 22, 0, tzinfo=CHICAGO_TZ)
    check("seeded file: Bulls exit hour surges camera 1911",
          event_surge_factor(coords[0], coords[1], at) == 1.10)
    at = datetime(2026, 12, 3, 18, 0, tzinfo=CHICAGO_TZ)
    check("seeded file: no surge before the game ends",
          event_surge_factor(coords[0], coords[1], at) == 1.0)
    # Soldier Field cameras: Bears vs Jaguars 2026-12-06 12:00-15:30.
    coords_sf = events.camera_coords("2291")  # Roosevelt, ~1.9 km
    assert coords_sf is not None
    at = datetime(2026, 12, 6, 16, 0, tzinfo=CHICAGO_TZ)
    check("seeded file: Bears exit hour surges camera 2291",
          event_surge_factor(coords_sf[0], coords_sf[1], at) == 1.10)
    # Wrigley: no events in the Dec-Mar window -> no surge ever.
    coords_wr = events.camera_coords("1091")  # Irving Park, ~1.2 km
    assert coords_wr is not None
    at = datetime(2026, 12, 5, 22, 0, tzinfo=CHICAGO_TZ)
    check("seeded file: no Wrigley events in window -> 1.0",
          event_surge_factor(coords_wr[0], coords_wr[1], at) == 1.0)

    # 12. manual supplement: the 4 coordinate-less cameras ---------
    # Geocoded 2026-12-03 (data/camera_coords_manual.csv); the
    # segment map has empty rows for them, so without the supplement
    # camera_coords returns None. All four are far from every venue,
    # so the surge factor at their points is 1.0 even in a window.
    events.clear_cache()
    for cam, lat, lon in (
            ("1623", 41.9324, -87.66839),    # Ashland & Diversey
            ("2552", 41.68477, -87.64257),   # 115th & Halsted
            ("2592", 41.7068, -87.64314),    # Halsted & 103rd
            ("2662", 41.75161, -87.57599)):  # Jeffery & 79th
        got = events.camera_coords(cam)
        assert got is not None, f"camera {cam} has no coordinates"
        check(f"manual supplement: camera {cam} resolves",
              abs(got[0] - lat) < 1e-9 and abs(got[1] - lon) < 1e-9)
        at = datetime(2026, 12, 3, 22, 0, tzinfo=CHICAGO_TZ)
        check(f"manual supplement: camera {cam} far from venues "
              f"-> no surge",
              event_surge_factor(got[0], got[1], at) == 1.0)
    check("manual supplement: unknown camera still None",
          events.camera_coords("999999") is None)

    print(f"\nALL {passed} EVENT-SURGE CHECKS PASSED")


if __name__ == "__main__":
    main()
