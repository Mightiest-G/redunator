#!/usr/bin/env python3
"""Chunk-B expansion tests: closures, camera diff, McCormick, CTA.

Run: python3 scripts/test_expansion_b.py
"""
from __future__ import annotations

import sys
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from fetch_cameras import diff_cameras, parse_red_light, parse_speed
from fetch_closures import parse_closures
from fetch_events import parse_mccormick
from cta_alerts import parse_alerts

FAIL = []


def check(name, cond, detail=""):
    print(("[PASS] " if cond else "[FAIL] ") + name
          + (f" — {detail}" if detail and not cond else ""))
    if not cond:
        FAIL.append(name)


TODAY = date(2026, 12, 15)
END = date(2027, 3, 15)

rows = [
    {"applicationnumber": "DOT1", "applicationdescription": "Work",
     "applicationstatus": "Open", "streetclosure": "Full",
     "applicationstartdate": "2026-12-10T00:00:00.000",
     "applicationexpiredate": "2027-01-10T00:00:00.000",
     "streetnumberfrom": "100", "direction": "W",
     "streetname": "MADISON", "suffix": "ST",
     "latitude": "41.88", "longitude": "-87.63"},
    {"applicationnumber": "DOT2", "applicationstatus": "Open",
     "streetclosure": "Sidewalk",
     "applicationstartdate": "2026-12-10T00:00:00.000",
     "applicationexpiredate": "2027-01-10T00:00:00.000",
     "latitude": "41.88", "longitude": "-87.63"},
    {"applicationnumber": "DOT3", "applicationstatus": "Closed",
     "streetclosure": "Full",
     "applicationstartdate": "2112-08-25T00:00:00.000",
     "applicationexpiredate": "2112-08-25T00:00:00.000",
     "latitude": "41.95", "longitude": "-87.69"},
    {"applicationnumber": "DOT4", "applicationstatus": "Open",
     "streetclosure": "Partial",
     "applicationstartdate": "2026-06-01T00:00:00.000",
     "applicationexpiredate": "2026-07-01T00:00:00.000",
     "latitude": "41.88", "longitude": "-87.63"},
]
got = parse_closures(rows, TODAY, END)
check("closures: only open roadway closure in window",
      [c["id"] for c in got] == ["DOT1"], repr(got))

rl = parse_red_light([{
    "intersection": "State and 79th", "first_approach": "NB",
    "second_approach": "SB", "go_live_date": "2026-12-01T00:00:00.000",
    "latitude": "41.75", "longitude": "-87.62"}], TODAY)
check("red-light parse + approaches + recent flag",
      rl[0]["approaches"] == ["NB", "SB"] and rl[0]["recent_go_live"])
sp = parse_speed([{
    "id": "1", "location_id": "CHI001", "address": "100 W Madison",
    "first_approach": "EB", "go_live_date": "2013-09-06T00:00:00.000",
    "latitude": "41.88", "longitude": "-87.63"}], TODAY)
check("speed parse, not recent", not sp[0]["recent_go_live"])

old = rl + sp
new = [dict(rl[0], latitude=41.76),
       {"key": "speed:chi999", "type": "speed", "name": "New St",
        "approaches": ["NB"], "go_live_date": "2026-12-14",
        "recent_go_live": True, "latitude": 41.9, "longitude": -87.7}]
d = diff_cameras(old, new)
check("diff: 1 new, 1 removed, 1 moved",
      len(d["new"]) == 1 and len(d["removed"]) == 1
      and len(d["moved"]) == 1, repr(d))

mcc = parse_mccormick([{
    "id": "32848", "title": "The Midwest Clinic 2026",
    "startDT": "2026-12-16T08:00:00", "endDT": "2026-12-18T17:00:00",
    "venue": "WEST BUILDING"}], TODAY, END)
check("mccormick parse multi-day",
      len(mcc) == 1 and mcc[0]["venue"] == "McCormick Place"
      and mcc[0]["end"].startswith("2026-12-18"), repr(mcc))
check("mccormick out-of-window dropped",
      parse_mccormick([{"id": "x", "title": "Old",
                        "startDT": "2026-01-01T08:00:00",
                        "endDT": "2026-01-02T17:00:00"}],
                      TODAY, END) == [])

alerts = parse_alerts({"CTAAlerts": {"Alert": [{
    "AlertId": "1", "Headline": "Delay", "SeverityScore": "40",
    "ImpactedService": {"Service": {"ServiceId": "22"}}}]}})
check("cta parse single-service dict",
      alerts[0]["routes"] == ["22"], repr(alerts))

print(f"\nEXPANSION-B TESTS: {8 - len(FAIL)}/8 passed")
sys.exit(1 if FAIL else 0)
