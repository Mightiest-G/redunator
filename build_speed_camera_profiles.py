#!/usr/bin/env python3
"""Build speed-camera serving profiles from Chicago dataset hhkd-xvj4.

WHY THIS EXISTS / WHAT FAILED BEFORE
------------------------------------
SPEED_JOIN_FINDINGS.md (2026-11-16): speed-camera data as FEATURES for
the red-light model did not help (per-camera neighbour correlation
~0.02; the apparent gain was a date/staleness artifact). That verdict
stands and this script does NOT revisit it: no model is trained, no
red-light feature changes, serving flip stays held.

This is the other use of the data: speed cameras as their OWN risk
layer, alongside red-light cameras. Each speed camera gets an honest
historical profile — observed average violations/day over a recent
window — which the backend serves at GET /speed_cameras with
camera_type="speed". These are OBSERVED historical averages, not model
predictions, and the API labels them that way.

DATA
----
hhkd-xvj4 "Speed Camera Violations": one row per camera per day
(camera_id CHI###, address, latitude, longitude, violations). Daily
granularity only — no hour-of-day, so no hourly speed curve is built
or implied. There is no speed-camera asset/locations dataset with a
camera_id (see ingest.py), so location/address come from the
violation rows themselves (median lat/lon, most recent address).

AGGREGATION CHOICES (documented so they can be challenged)
----------------------------------------------------------
- Window: the last WINDOW_DAYS (180) days ending at the dataset's
  max violation_date. The portal lags real time (max was 2026-10-07
  when checked 2026-12-15), so the window is anchored to the DATA,
  not to today, and the window dates ship in the CSV + API response.
- Denominator: calendar days from the camera's first to last reported
  day inside the window, inclusive. The dataset omits many zero/low
  days for quiet cameras (reported-day counts ranged 33-181 of 181 in
  the 2026-04-10..2026-10-07 window), so a reported-days-only mean
  would inflate quiet cameras. Missing day inside the span = 0, the
  same convention features.py uses for red-light cameras. A camera
  installed mid-window is not penalised for days before its first
  report. Caveat: a camera REMOVED mid-window keeps its span short
  and can look hotter than it is; n_reported_days + last_reported
  ship so the app/API consumer can see staleness.
- Weekday/weekend and CPS school-day / non-school-day splits use the
  same calendar denominator restricted to those day types inside the
  camera's span (features.cps_school_flags — Chicago speed cameras
  sit in school/park zones, so the school split is the meaningful
  one; it is descriptive, not a claim about enforcement hours).
- Bands are NOT computed here. Thresholds live in backend/config.py
  (SPEED_BAND_*) so there is one source of truth; this CSV carries
  the raw averages.

Output: data/processed/speed_camera_profiles.csv (committed; the
backend reads it at serving time like camera_profiles.csv).

Usage: python build_speed_camera_profiles.py [--window-days 180]
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import pandas as pd
import requests

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))

from features import cps_school_flags  # noqa: E402

SODA_JSON = "https://data.cityofchicago.org/resource/hhkd-xvj4.json"
OUT_PATH = ROOT / "data" / "processed" / "speed_camera_profiles.csv"
WINDOW_DAYS = 180
PAGE_SIZE = 50000


def fetch_window(window_days: int) -> tuple[pd.DataFrame, pd.Timestamp, pd.Timestamp]:
    """All hhkd-xvj4 rows in the last `window_days` days of DATA."""
    r = requests.get(SODA_JSON, params={"$select": "max(violation_date)"},
                     timeout=60)
    r.raise_for_status()
    end = pd.Timestamp(r.json()[0]["max_violation_date"]).normalize()
    start = end - pd.Timedelta(days=window_days - 1)
    rows: list[dict] = []
    offset = 0
    while True:
        r = requests.get(SODA_JSON, params={
            "$limit": PAGE_SIZE, "$offset": offset,
            "$where": f"violation_date >= '{start.date()}'",
            "$order": "violation_date,camera_id",
        }, timeout=120)
        r.raise_for_status()
        batch = r.json()
        rows.extend(batch)
        if len(batch) < PAGE_SIZE:
            break
        offset += PAGE_SIZE
    df = pd.DataFrame(rows)
    df["date"] = pd.to_datetime(df["violation_date"]).dt.normalize()
    df["violations"] = df["violations"].astype(float)
    df["latitude"] = pd.to_numeric(df["latitude"], errors="coerce")
    df["longitude"] = pd.to_numeric(df["longitude"], errors="coerce")
    # Same max-dedup convention as speed_features.py: if a camera-day
    # somehow appears twice, keep the larger count.
    df = (df.sort_values("violations")
            .drop_duplicates(["camera_id", "date"], keep="last"))
    return df, start, end


def _split_mean(daily: pd.Series, mask: pd.Series) -> float | None:
    """Mean violations per calendar day over the masked days of span."""
    n = int(mask.sum())
    if n == 0:
        return None
    return round(float(daily[mask].sum()) / n, 2)


def build_profiles(df: pd.DataFrame, start: pd.Timestamp,
                   end: pd.Timestamp) -> pd.DataFrame:
    out = []
    for cam, g in df.groupby("camera_id"):
        g = g.sort_values("date")
        first, last = g["date"].min(), g["date"].max()
        span = pd.date_range(first, last, freq="D")
        daily = g.set_index("date")["violations"].reindex(span, fill_value=0.0)
        flags = cps_school_flags(pd.Series(span))
        is_school = pd.Series(flags["is_school_day"].to_numpy() == 1,
                              index=span)
        is_weekday = pd.Series([d.weekday() < 5 for d in span], index=span)
        out.append({
            "camera_id": cam,
            "camera_type": "speed",
            "address": g.iloc[-1].get("address"),
            "latitude": round(float(g["latitude"].median()), 6),
            "longitude": round(float(g["longitude"].median()), 6),
            "typical_daily": round(float(daily.sum()) / len(span), 2),
            "typical_weekday": _split_mean(daily, is_weekday),
            "typical_weekend": _split_mean(daily, ~is_weekday),
            "typical_school_day": _split_mean(daily, is_school),
            "typical_non_school_day": _split_mean(daily, ~is_school),
            "n_reported_days": int(len(g)),
            "span_days": int(len(span)),
            "first_reported": first.date().isoformat(),
            "last_reported": last.date().isoformat(),
            "window_start": start.date().isoformat(),
            "window_end": end.date().isoformat(),
        })
    prof = pd.DataFrame(out).sort_values(
        "typical_daily", ascending=False).reset_index(drop=True)
    return prof


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--window-days", type=int, default=WINDOW_DAYS)
    ap.add_argument("--out", default=str(OUT_PATH))
    args = ap.parse_args(argv)
    df, start, end = fetch_window(args.window_days)
    print(f"fetched {len(df):,} camera-days, {df['camera_id'].nunique()} "
          f"cameras, window {start.date()}..{end.date()}")
    prof = build_profiles(df, start, end)
    Path(args.out).parent.mkdir(parents=True, exist_ok=True)
    prof.to_csv(args.out, index=False)
    print(f"wrote {args.out}: {len(prof)} speed cameras")
    print(prof["typical_daily"].describe(
        percentiles=[.1, .25, .5, .75, .9, .95]).round(2).to_string())
    print("top 5:\n", prof.head(5)[["camera_id", "address",
                                   "typical_daily"]].to_string(index=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
