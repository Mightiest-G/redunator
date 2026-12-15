#!/usr/bin/env python3
"""Fetch Chicago street closures/construction permits -> data/closures.json.

Source: Transportation Department Permits (Socrata ``pubx-yq2d``,
data.cityofchicago.org, updated daily; verified live 2026-12-15).
Filtered to Open/Issued permits whose ``streetclosure`` is Full /
Partial / Curblane / Intermitte(nt), overlapping the next 90 days,
with coordinates. Sidewalk/None/NA closures excluded (no roadway
impact). Dates in this dataset occasionally contain typos (year
2112 rows exist); sanity bounds drop them.

Audit-only downstream: closures near a camera are reported in the
/live/risk audit block; they do NOT change serving math
(adjustment_applied stays False).

Usage: python scripts/fetch_closures.py [--days 90] [--output PATH]
"""
from __future__ import annotations

import argparse
import json
import sys
import urllib.parse
import urllib.request
from datetime import date, datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

CHICAGO_TZ = ZoneInfo("America/Chicago")
REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = REPO_ROOT / "data" / "closures.json"
DATASET = "pubx-yq2d"
USER_AGENT = "redunator-closures-feed/1.0 (+github.com/Mightiest-G/redunator)"
ROADWAY_CLOSURES = {"Full", "Partial", "Curblane", "Intermitte"}


def _get_json(url: str, timeout: int = 60):
    req = urllib.request.Request(url, headers={
        "User-Agent": USER_AGENT, "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def parse_closures(rows: list, start_d: date, end_d: date) -> list[dict]:
    out = []
    for r in rows or []:
        if r.get("streetclosure") not in ROADWAY_CLOSURES:
            continue
        if r.get("applicationstatus") not in ("Open", "Issued"):
            continue
        try:
            start = date.fromisoformat(
                (r.get("applicationstartdate") or "")[:10])
            expire = date.fromisoformat(
                (r.get("applicationexpiredate") or "")[:10])
            lat = float(r["latitude"]); lon = float(r["longitude"])
        except (ValueError, KeyError, TypeError):
            continue
        # Dataset typos: years like 2112. Sane bounds only.
        if not (2020 <= start.year <= end_d.year + 1):
            continue
        if expire < start_d or start > end_d:
            continue
        street = " ".join(str(r.get(k) or "") for k in
                          ("streetnumberfrom", "direction",
                           "streetname", "suffix")).strip()
        out.append({
            "id": r.get("applicationnumber") or r.get("uniquekey"),
            "description": r.get("applicationdescription") or "",
            "closure": r["streetclosure"],
            "street": " ".join(street.split()),
            "detail": (r.get("detail") or "")[:200],
            "start": start.isoformat(), "end": expire.isoformat(),
            "latitude": lat, "longitude": lon,
            "source": "cdot-permits",
        })
    out.sort(key=lambda c: (c["start"], c["street"]))
    return out


def fetch_closures(start_d: date, end_d: date) -> list[dict]:
    where = (
        f"applicationexpiredate >= '{start_d}T00:00:00' "
        f"AND applicationstartdate <= '{end_d}T23:59:59' "
        "AND applicationstatus IN ('Open','Issued') "
        "AND streetclosure IN ('Full','Partial','Curblane',"
        "'Intermitte') AND latitude IS NOT NULL")
    rows, offset = [], 0
    while True:
        q = urllib.parse.urlencode({
            "$limit": 5000, "$offset": offset, "$where": where,
            "$order": "applicationstartdate ASC",
            "$select": ("applicationnumber,uniquekey,"
                        "applicationdescription,applicationstatus,"
                        "applicationstartdate,applicationexpiredate,"
                        "streetnumberfrom,direction,streetname,suffix,"
                        "streetclosure,detail,latitude,longitude")})
        batch = _get_json(
            f"https://data.cityofchicago.org/resource/{DATASET}.json?{q}")
        rows.extend(batch)
        if len(batch) < 5000:
            break
        offset += 5000
    return parse_closures(rows, start_d, end_d)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--days", type=int, default=90)
    ap.add_argument("--output", default=str(DEFAULT_OUTPUT))
    args = ap.parse_args(argv)
    today = date.today()
    end_d = today + timedelta(days=args.days)
    try:
        closures = fetch_closures(today, end_d)
    except Exception as e:
        print(f"ERROR: closures fetch FAILED: {e} — previous "
              "closures.json untouched", file=sys.stderr)
        return 1
    if not closures:
        print("WARNING: ZERO closures in window (dataset stale?)",
              file=sys.stderr)
    by_type: dict[str, int] = {}
    for c in closures:
        by_type[c["closure"]] = by_type.get(c["closure"], 0) + 1
    out = {
        "source": "Chicago open data pubx-yq2d (CDOT permits)",
        "window": {"start": today.isoformat(), "end": end_d.isoformat()},
        "fetched_at": datetime.now(CHICAGO_TZ).isoformat(),
        "counts_by_closure": by_type,
        "closures": closures,
    }
    p = Path(args.output)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(out, indent=2) + "\n")
    print(f"Wrote {len(closures)} closures to {p} ({by_type})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
