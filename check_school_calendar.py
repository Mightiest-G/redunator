#!/usr/bin/env python3
"""Check the CPS school-calendar feature (features.py).

Verifies, without touching any model file or the backend:
  1. `cps_school_flags` returns the right (is_school_day, school_break)
     for known dates straight from the published CPS calendars
     (one in-session day, one break day, one summer day, plus
     boundaries, single non-attendance days, the strike / work-stoppage
     closures, and the COVID remote-learning period).
  2. The built parquet (if present) carries both columns as int8 with
     no NaNs, and the flag is a pure function of the date — every camera
     shares the same flag on a given date, so it cannot depend on
     violation data (no leakage).
  3. Per-school-year in-session day counts reconcile with the student
     attendance totals published in the CPS calendars (where published).

Usage:
    ~/workspace/redunator-venv/bin/python check_school_calendar.py
"""
from __future__ import annotations

import sys
from pathlib import Path

import pandas as pd

BASE = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE))

from features import CPS_SCHOOL_YEARS, cps_school_flags  # noqa: E402

# date -> (expected is_school_day, expected school_break, why)
SPOT_CHECKS = {
    # --- in-session days ---
    "2025-09-02": (1, 0, "first week of SY25-26, regular Tuesday"),
    "2014-09-02": (1, 0, "first day SY14-15"),
    "2015-06-19": (1, 0, "last day SY14-15 (revised 03.04.15)"),
    "2026-06-04": (1, 0, "last day SY25-26"),
    "2019-11-27": (1, 0, "strike make-up day (was non-attendance pre-amendment)"),
    "2020-01-02": (1, 0, "strike make-up day, inside winter-break window"),
    "2020-01-03": (1, 0, "strike make-up day, inside winter-break window"),
    "2020-03-17": (1, 0, "COVID building closure starts; remote learning in session"),
    "2020-09-08": (1, 0, "first day SY20-21 (remote)"),
    "2026-08-24": (1, 0, "first day SY26-27"),
    "2026-10-29": (1, 0, "last date in the feature table, regular Thursday"),
    # --- Veterans Day: CPS in session, federal calendar observes it ---
    "2017-11-10": (1, 0, "CPS did NOT observe Veterans Day in SY17-18"),
    "2022-11-11": (1, 0, "CPS did NOT observe Veterans Day in SY22-23"),
    "2024-11-11": (1, 0, "CPS did NOT observe Veterans Day in SY24-25"),
    # --- multi-day breaks ---
    "2025-12-24": (0, 2, "winter break SY25-26"),
    "2026-01-02": (0, 2, "winter break SY25-26, last day"),
    "2026-03-25": (0, 3, "spring break SY25-26"),
    "2024-11-27": (0, 4, "Thanksgiving break SY24-25"),
    "2023-11-21": (0, 4, "Thanksgiving week SY23-24 (no instruction all week)"),
    "2022-11-22": (0, 4, "Thanksgiving break SY22-23"),
    # --- summer ---
    "2025-07-15": (0, 1, "summer 2025"),
    "2014-07-15": (0, 1, "summer 2014 (before first term in table)"),
    "2026-06-05": (0, 1, "day after last day SY25-26"),
    "2026-08-10": (0, 1, "summer 2026, before SY26-27 starts"),
    # --- single non-attendance days (code 5) ---
    "2025-09-01": (0, 5, "Labor Day (also is_holiday)"),
    "2025-09-26": (0, 5, "professional development day SY25-26"),
    "2026-01-05": (0, 5, "professional development day SY25-26"),
    "2024-11-05": (0, 5, "Election Day SY24-25"),
    "2021-11-12": (0, 5, "Vaccine Awareness Day SY21-22"),
    "2016-04-01": (0, 5, "one-day CTU strike"),
    "2016-03-25": (0, 5, "furlough day (Good Friday)"),
    "2019-10-18": (0, 5, "CTU strike, Friday of week 1"),
    "2019-10-31": (0, 5, "CTU strike, 11th missed day"),
    "2022-01-06": (0, 5, "CTU work stoppage"),
    "2022-01-11": (0, 5, "CTU work stoppage, last day"),
    "2026-09-25": (0, 5, "professional development day SY26-27"),
    # --- weekends (in term) ---
    "2025-09-06": (0, 6, "Saturday in term"),
    "2025-09-07": (0, 6, "Sunday in term"),
    # --- weekend inside a break reads as the break, not weekend ---
    "2025-12-27": (0, 2, "Saturday inside winter break"),
    "2025-07-05": (0, 1, "Saturday in summer"),
}

# Published student-attendance-day totals from the CPS calendars.
# These are PER STUDENT: a student misses one day per split
# parent-teacher pair, so the district-wide count this flag produces
# is the published total PLUS one per split pair (see the
# CPS_SCHOOL_YEARS note). Expected district-wide counts:
#   2018-19: 178 + 2 pairs = 180.  2023-24: 176 + 1 pair = 177.
#   2021-22: 177 scheduled - 5 stoppage days + 2 pairs = 174.
#   2019-20: 178 scheduled (SY18-19 standard) - 11 strike days
#            + 5 make-up days + 2 pairs = 174.
#   2022-23 / 2024-25 / 2025-26 / 2026-27: 176 + 0 pairs.
# 2014-15, 2015-16 (proposal only, not the final calendar), 2016-17,
# 2017-18 and 2020-21 have no firm published total on file, so they
# are reported, not asserted.
PUBLISHED_TOTALS = {
    "2018-19": 180, "2019-20": 174, "2021-22": 174, "2022-23": 176,
    "2023-24": 177, "2024-25": 176, "2025-26": 176, "2026-27": 176,
}


def main() -> int:
    failures = 0

    # --- 1. spot checks on the pure calendar function ---
    dates = pd.to_datetime(list(SPOT_CHECKS))
    flags = cps_school_flags(pd.Series(dates))
    print("--- spot checks (cps_school_flags, date-only) ---")
    for date, (exp_school, exp_break, why) in SPOT_CHECKS.items():
        row = flags.loc[pd.Timestamp(date)]
        ok = (int(row["is_school_day"]) == exp_school
              and int(row["school_break"]) == exp_break)
        failures += not ok
        print(f"{'PASS' if ok else 'FAIL'}  {date}  "
              f"is_school_day={int(row['is_school_day'])} "
              f"school_break={int(row['school_break'])}  "
              f"(expected {exp_school}/{exp_break})  {why}")

    # --- 2. parquet checks (only if the built table has the columns) ---
    parquet = BASE / "data" / "processed" / "red_light_features.parquet"
    print("\n--- parquet checks ---")
    if not parquet.exists():
        print("SKIP: parquet not built yet (run features.py first)")
        return 1 if failures else 0
    df = pd.read_parquet(parquet, columns=["camera_id", "date", "violations",
                                           "is_holiday", "is_school_day",
                                           "school_break"])
    for col in ("is_school_day", "school_break"):
        if col not in df.columns:
            print(f"FAIL: column {col} missing from parquet")
            return 1
    print(f"rows: {len(df):,}  dates: {df['date'].nunique()}  "
          f"cameras: {df['camera_id'].nunique()}")
    for col in ("is_school_day", "school_break"):
        print(f"{col}: dtype={df[col].dtype}  NaN={int(df[col].isna().sum())}  "
              f"values={sorted(df[col].unique().tolist())}")
        if str(df[col].dtype) != "int8" or df[col].isna().any():
            print(f"FAIL: {col} dtype/NaN")
            failures += 1
    # Leakage: the flag must be a pure function of the date — every
    # camera on the same date shares it, whatever its violations are.
    nunique = df.groupby("date")[["is_school_day", "school_break"]].nunique()
    bad = nunique[(nunique > 1).any(axis=1)]
    print(f"dates where cameras disagree on the flag: {len(bad)} "
          f"(must be 0 — flag depends only on the date, not violations)")
    if len(bad):
        print(f"FAIL: {bad.head().to_dict()}")
        failures += 1
    # Consistency: is_school_day == 1 exactly when school_break == 0.
    inconsistent = int(((df["is_school_day"] == 1)
                        != (df["school_break"] == 0)).sum())
    print(f"rows where is_school_day disagrees with school_break==0: "
          f"{inconsistent} (must be 0)")
    failures += inconsistent > 0
    # Veterans Day disagreement with the federal-holiday flag, by design.
    vet = df[df["date"].isin(pd.to_datetime(
        ["2017-11-10", "2022-11-11", "2024-11-11"]))]
    vet_ok = bool(((vet["is_holiday"] == 1)
                   & (vet["is_school_day"] == 1)).all())
    print(f"Veterans Day non-observance (is_holiday=1, is_school_day=1 "
          f"on 2017-11-10 / 2022-11-11 / 2024-11-11): "
          f"{'PASS' if vet_ok else 'FAIL'} ({len(vet):,} rows)")
    failures += not vet_ok
    # Spot-check the same dates inside the parquet.
    check_dates = pd.to_datetime(["2025-09-02", "2025-12-24",
                                  "2025-07-15", "2016-04-01"])
    sub = (df[df["date"].isin(check_dates)]
           .drop_duplicates("date").set_index("date"))
    for date, (exp_school, exp_break, _) in [
            (d, SPOT_CHECKS[d]) for d in
            ("2025-09-02", "2025-12-24", "2025-07-15", "2016-04-01")]:
        row = sub.loc[pd.Timestamp(date)]
        ok = (int(row["is_school_day"]) == exp_school
              and int(row["school_break"]) == exp_break)
        print(f"{'PASS' if ok else 'FAIL'}  parquet {date}: "
              f"is_school_day={int(row['is_school_day'])} "
              f"school_break={int(row['school_break'])}")
        failures += not ok

    # --- 3. per-year in-session counts vs published totals ---
    print("\n--- in-session weekdays per school year ---")
    all_flags = cps_school_flags(
        pd.Series(pd.date_range("2014-07-01", "2027-06-30", freq="D")))
    for year, first, last, *_ in CPS_SCHOOL_YEARS:
        n = int(all_flags.loc[first:last, "is_school_day"].sum())
        pub = PUBLISHED_TOTALS.get(year)
        status = ""
        if pub is not None:
            status = "MATCH" if n == pub else f"MISMATCH (expected {pub})"
            failures += n != pub
        print(f"{year}: {n} in-session days (district-wide)  "
              f"{'(expected district-wide: ' + str(pub) + ', ' + status + ')' if pub else '(no published total on file)'}")

    print(f"\n{'ALL CHECKS PASSED' if failures == 0 else f'{failures} FAILURE(S)'}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
