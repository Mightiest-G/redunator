#!/usr/bin/env python3
"""Snapshot + diff Chicago camera locations (new-camera detection).

Sources (Socrata, verified live 2026-12-15):
* Red Light Camera Locations ``thvf-6diy`` (300 rows): intersection,
  first/second/third approach, go_live_date, lat/lon.
* Speed Camera Locations ``4i42-qv3h`` (209 rows): id, location_id,
  address, approaches, go_live_date, lat/lon.

Writes ``data/cameras_snapshot.json`` (current baseline, incl.
approach geometry used as the signal-timing proxy — see
docs/SIGNAL_TIMING_PROXY.md) and ``data/camera_changes.json``
(new / removed / moved vs the previous snapshot). First run has no
previous snapshot: everything is baseline, changes empty, noted.

Warning period: neither dataset carries a warning-period flag.
Proxy used, labeled as such: go_live_date within the last 30 days
=> ``recent_go_live: true`` (Chicago typically warns before fining
at new cameras, but the dataset does not confirm it — do not
present as fact).

Unknown/new cameras connect to existing skip-and-log handling:
detection reports them here; serving skips cameras it has no
history for until retrain includes them.

Usage: python scripts/fetch_cameras.py [--snapshot PATH]
                                      [--changes PATH]
"""
from __future__ import annotations

import argparse
import json
import math
import sys
import urllib.request
from datetime import date, datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

CHICAGO_TZ = ZoneInfo("America/Chicago")
REPO_ROOT = Path(__file__).resolve().parents[1]
USER_AGENT = "redunator-camera-diff/1.0 (+github.com/Mightiest-G/redunator)"
RECENT_DAYS = 30
MOVED_THRESHOLD_M = 50.0


def _get_json(url: str, timeout: int = 60):
    req = urllib.request.Request(url, headers={
        "User-Agent": USER_AGENT, "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _approaches(r: dict) -> list[str]:
    return [r[k] for k in ("first_approach", "second_approach",
                           "third_approach") if r.get(k)]


def parse_red_light(rows: list, today: date) -> list[dict]:
    out = []
    for r in rows or []:
        try:
            lat = float(r["latitude"]); lon = float(r["longitude"])
        except (KeyError, TypeError, ValueError):
            continue
        name = (r.get("intersection") or "").strip()
        go_live = (r.get("go_live_date") or "")[:10]
        out.append({
            "key": f"red_light:{name.lower()}",
            "type": "red_light", "name": name,
            "approaches": _approaches(r), "go_live_date": go_live,
            "recent_go_live": _recent(go_live, today),
            "latitude": lat, "longitude": lon,
        })
    return out


def parse_speed(rows: list, today: date) -> list[dict]:
    out = []
    for r in rows or []:
        try:
            lat = float(r["latitude"]); lon = float(r["longitude"])
        except (KeyError, TypeError, ValueError):
            continue
        loc = (r.get("location_id") or r.get("id") or "").strip()
        go_live = (r.get("go_live_date") or "")[:10]
        out.append({
            "key": f"speed:{loc.lower()}",
            "type": "speed", "name": (r.get("address") or "").strip(),
            "location_id": loc, "approaches": _approaches(r),
            "go_live_date": go_live,
            "recent_go_live": _recent(go_live, today),
            "latitude": lat, "longitude": lon,
        })
    return out


def _recent(go_live: str, today: date) -> bool:
    try:
        d = date.fromisoformat(go_live)
    except ValueError:
        return False
    return today - timedelta(days=RECENT_DAYS) <= d <= today


def _dist_m(a: dict, b: dict) -> float:
    p = math.radians
    dlat = p(b["latitude"] - a["latitude"])
    dlon = p(b["longitude"] - a["longitude"])
    h = (math.sin(dlat / 2) ** 2 + math.cos(p(a["latitude"]))
         * math.cos(p(b["latitude"])) * math.sin(dlon / 2) ** 2)
    return 6371000 * 2 * math.asin(math.sqrt(h))


def diff_cameras(old: list[dict], new: list[dict]) -> dict:
    old_by = {c["key"]: c for c in old}
    new_by = {c["key"]: c for c in new}
    added = [new_by[k] for k in sorted(new_by.keys() - old_by.keys())]
    removed = [old_by[k] for k in sorted(old_by.keys() - new_by.keys())]
    moved = []
    for k in sorted(old_by.keys() & new_by.keys()):
        d = _dist_m(old_by[k], new_by[k])
        if d > MOVED_THRESHOLD_M:
            moved.append({"key": k, "name": new_by[k]["name"],
                          "moved_m": round(d, 1),
                          "from": [old_by[k]["latitude"],
                                   old_by[k]["longitude"]],
                          "to": [new_by[k]["latitude"],
                                 new_by[k]["longitude"]]})
    return {"new": added, "removed": removed, "moved": moved}


def fetch_all(today: date) -> list[dict]:
    rl = _get_json("https://data.cityofchicago.org/resource/"
                   "thvf-6diy.json?$limit=5000")
    sp = _get_json("https://data.cityofchicago.org/resource/"
                   "4i42-qv3h.json?$limit=5000")
    cams = parse_red_light(rl, today) + parse_speed(sp, today)
    cams.sort(key=lambda c: c["key"])
    return cams


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--snapshot",
                    default=str(REPO_ROOT / "data"
                                / "cameras_snapshot.json"))
    ap.add_argument("--changes",
                    default=str(REPO_ROOT / "data"
                                / "camera_changes.json"))
    args = ap.parse_args(argv)
    today = date.today()
    snap_path, ch_path = Path(args.snapshot), Path(args.changes)
    old = []
    if snap_path.exists():
        try:
            old = json.loads(snap_path.read_text()).get("cameras", [])
        except (ValueError, OSError) as e:
            print(f"WARNING: unreadable previous snapshot: {e}",
                  file=sys.stderr)
    try:
        cams = fetch_all(today)
    except Exception as e:
        print(f"ERROR: camera fetch FAILED: {e} — snapshot "
              "untouched", file=sys.stderr)
        return 1
    if not cams:
        print("ERROR: ZERO cameras returned — snapshot untouched",
              file=sys.stderr)
        return 1
    changes = diff_cameras(old, cams) if old else {
        "new": [], "removed": [], "moved": [],
        "note": "first snapshot — baseline, no previous to diff"}
    counts = {"red_light": sum(c["type"] == "red_light" for c in cams),
              "speed": sum(c["type"] == "speed" for c in cams)}
    snap_path.parent.mkdir(parents=True, exist_ok=True)
    snap_path.write_text(json.dumps({
        "source": "Chicago open data thvf-6diy + 4i42-qv3h",
        "fetched_at": datetime.now(CHICAGO_TZ).isoformat(),
        "counts": counts, "cameras": cams}, indent=2) + "\n")
    ch_path.write_text(json.dumps({
        "checked_at": datetime.now(CHICAGO_TZ).isoformat(),
        "counts": {k: len(changes[k]) for k in
                   ("new", "removed", "moved")},
        **changes}, indent=2) + "\n")
    print(f"Cameras: {counts}; new={len(changes['new'])} "
          f"removed={len(changes['removed'])} "
          f"moved={len(changes['moved'])}")
    for c in changes["new"]:
        print(f"  NEW {c['type']}: {c['name']} "
              f"(go-live {c['go_live_date'] or 'unknown'}) — "
              "serving skip-and-log until retrain")
    return 0


if __name__ == "__main__":
    sys.exit(main())
