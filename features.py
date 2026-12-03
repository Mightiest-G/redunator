#!/usr/bin/env python3
"""
Redunator Phase 2 — Feature engineering (step 2 of the data pipeline).

Builds the modeling table from the ingested Chicago red-light camera
violations data (data/raw/red_light_violations.csv) and writes
data/processed/red_light_features.parquet.

Target: daily red-light violations per camera (one row per camera-day).

Design decisions (all documented in data/processed/FEATURES_SUMMARY.md):
  * Dedup: keep the MAX violations per (camera_id, date). Never sum
    (that double-counts a re-issued portal row).
  * Null camera_id rows (289) are DROPPED — they cannot be attributed to
    any camera (spread over 112 intersections, 2014-07-01..2017-09-01,
    almost all violations == 1).
  * Zero-fill: the raw file only has rows on days with >= 1 violation
    (min violations == 1), so missing camera-days are 0-violation days.
    The table is expanded to a full camera x day grid, but ONLY within
    each camera's active segments: a camera's activity is split into
    segments whenever consecutive observed dates are > 90 days apart
    (camera removed / reinstalled / long offline). No rows are created
    in the gaps between segments, or before a camera's first appearance
    or after its last.
  * Coordinates: per-camera median lat/lon backfilled from rows that
    have them. 4 cameras never have coordinates anywhere (1623, 2552,
    2592, 2662) and keep NaN lat/lon.
  * Intersection: the modal (most frequent) intersection string per
    camera. Addresses are truncated at 25 chars in the source and are
    never used as keys.
  * Holidays: `holidays` package (v0.108), US federal holidays,
    INCLUDING federally observed dates (Saturday holiday -> preceding
    Friday, Sunday holiday -> following Monday); 15 observed dates
    fall inside the table's range.
  * School calendar: Chicago Public Schools (CPS) in-session days,
    from the official CPS family/academic calendar published before
    each school year (see CPS_SCHOOL_YEARS below). `is_school_day`
    is 1 on days CPS classes are in session, 0 otherwise;
    `school_break` codes why not (1 summer, 2 winter break,
    3 spring break, 4 Thanksgiving break, 5 single non-attendance
    day, 6 weekend). NOTE: CPS did NOT observe Veterans Day in
    2017-18, 2022-23 or 2024-25, so on 2017-11-10, 2022-11-11 and
    2024-11-11 is_school_day == 1 while is_holiday == 1 — the two
    flags disagree there by design (federal vs CPS observance).
  * Lags / rolling means use ONLY past days (shifted), so no leakage.
  * Camera aggregates (cam_mean_pre_test / cam_std_pre_test) are
    computed over the zero-filled series EXCLUDING the final 3 months
    (data before 2026-08-01), so the train worker can use them with the
    recommended train/test split without leakage from the test window.

The speed-camera file is validated as loadable (row count, date range,
dedup pairs) for context only — no speed features are built here; the
primary feature table is red-light only.

Usage:
    python features.py            # builds from data/raw, writes parquet
    python features.py --check    # same, plus prints a verification block
"""

from __future__ import annotations

import argparse
from pathlib import Path

import holidays
import numpy as np
import pandas as pd

BASE = Path(__file__).resolve().parent
RAW = BASE / "data" / "raw"
OUT_DIR = BASE / "data" / "processed"
OUT_PATH = OUT_DIR / "red_light_features.parquet"

# --- constants -------------------------------------------------------------
RED_LIGHT_CSV = RAW / "red_light_violations.csv"
SPEED_CSV = RAW / "speed_violations.csv"
TEST_START = pd.Timestamp("2026-08-01")  # recommended test window start
GAP_SPLIT_DAYS = 90  # split a camera's activity if unobserved this long
SEASON_OF_MONTH = {12: 0, 1: 0, 2: 0,   # 0 winter, 1 spring, 2 summer, 3 fall
                   3: 1, 4: 1, 5: 1,
                   6: 2, 7: 2, 8: 2,
                   9: 3, 10: 3, 11: 3}

# Raw CSV headers are the lowercase SODA2 field names (ingest.py
# writes the SODA2 CSV verbatim; the old bulk export served
# UPPER-CASE headers with spaces). violation_date is ISO-8601
# (2016-06-29T00:00:00.000), parsed with pandas' default parser.
RED_COLS = {"intersection": "intersection", "camera_id": "camera_id",
            "violation_date": "violation_date", "violations": "violations",
            "latitude": "latitude", "longitude": "longitude"}
SPEED_COLS = {"camera_id": "camera_id", "violation_date": "violation_date",
              "violations": "violations"}


# --- step 1: load + clean red-light ---------------------------------------
def load_red_light() -> tuple[pd.DataFrame, dict]:
    """Load raw red-light CSV, normalise keys, dedup, drop null cameras."""
    log: dict = {}
    df = pd.read_csv(RED_LIGHT_CSV, usecols=list(RED_COLS),
                     parse_dates=["violation_date"])
    df = df.rename(columns=RED_COLS)
    log["raw_rows"] = len(df)

    # Camera IDs arrive as floats (1233.0); normalise to clean strings.
    null_cam = df["camera_id"].isna()
    log["null_camera_rows_dropped"] = int(null_cam.sum())
    log["null_camera_violations_lost"] = int(df.loc[null_cam, "violations"].sum())
    df = df.loc[~null_cam].copy()
    df["camera_id"] = df["camera_id"].astype(int).astype(str)

    # Dedup: keep MAX violations per (camera_id, date). Never sum.
    grouped = df.groupby(["camera_id", "violation_date"], observed=True)
    dup_sizes = grouped.size()
    dup_pairs = dup_sizes[dup_sizes > 1]
    log["duplicate_pairs"] = int(len(dup_pairs))
    log["duplicate_rows_involved"] = int(dup_pairs.sum())
    log["rows_removed_by_max_dedup"] = int(len(df) - len(dup_sizes))
    conflicting = (grouped["violations"].nunique() > 1)
    log["conflicting_pairs"] = int(conflicting.sum())
    log["exact_duplicate_pairs"] = int(len(dup_pairs) - conflicting.sum())
    df = grouped["violations"].max().reset_index()

    # Per-camera identity: modal intersection, median lat/lon.
    # (lat/lon + intersection are dropped by the groupby above, so
    #  re-derive them from the pre-dedup frame.)
    raw = pd.read_csv(RED_LIGHT_CSV, usecols=list(RED_COLS),
                      parse_dates=["violation_date"])
    raw = raw.rename(columns=RED_COLS)
    raw = raw.loc[raw["camera_id"].notna()].copy()
    raw["camera_id"] = raw["camera_id"].astype(int).astype(str)
    inter = (raw.groupby("camera_id")["intersection"]
             .agg(lambda s: s.mode(dropna=True).iloc[0]))
    coords = raw.groupby("camera_id")[["latitude", "longitude"]].median()
    identity = pd.concat([inter.rename("intersection"), coords], axis=1)
    log["cameras"] = int(identity.shape[0])
    log["cameras_never_with_coords"] = sorted(
        identity[identity["latitude"].isna()].index.tolist())
    df = df.merge(identity, on="camera_id", how="left")
    log["deduped_rows"] = len(df)
    return df, log


# --- step 2: expand to the camera x day grid ------------------------------
def expand_grid(df: pd.DataFrame) -> tuple[pd.DataFrame, dict]:
    """Zero-fill missing camera-days within each camera's active segments.

    A segment is a run of observed dates with no gap > GAP_SPLIT_DAYS.
    Returns the gridded frame plus a log of what was added.
    """
    log: dict = {}
    df = df.sort_values(["camera_id", "violation_date"]).reset_index(drop=True)
    df["prev_date"] = df.groupby("camera_id")["violation_date"].shift(1)
    df["gap"] = (df["violation_date"] - df["prev_date"]).dt.days
    df["new_segment"] = df["gap"].isna() | (df["gap"] > GAP_SPLIT_DAYS)
    df["segment_id"] = df.groupby("camera_id")["new_segment"].cumsum()

    segs = (df.groupby(["camera_id", "segment_id"])["violation_date"]
            .agg(["min", "max", "count"]).reset_index())
    log["n_segments"] = int(len(segs))
    log["cameras_with_multiple_segments"] = int(
        (segs.groupby("camera_id").size() > 1).sum())
    log["split_gaps_over_90d"] = int((df["gap"] > GAP_SPLIT_DAYS).sum())

    # Build the full date grid per segment (vectorised per segment).
    seg_ranges = [pd.date_range(r["min"], r["max"], freq="D")
                  for _, r in segs.iterrows()]
    grid = pd.DataFrame({
        "camera_id": np.repeat(segs["camera_id"].to_numpy(),
                               [len(x) for x in seg_ranges]),
        "segment_id": np.repeat(segs["segment_id"].to_numpy(),
                                [len(x) for x in seg_ranges]),
        "date": np.concatenate([x.to_numpy() for x in seg_ranges]),
    })
    grid = grid.merge(
        df[["camera_id", "violation_date", "violations"]].rename(
            columns={"violation_date": "date"}),
        on=["camera_id", "date"], how="left")
    grid["is_observed"] = grid["violations"].notna().astype("int8")
    grid["violations"] = grid["violations"].fillna(0).astype("int32")
    log["grid_rows"] = int(len(grid))
    log["zero_filled_rows"] = int((grid["violations"] == 0).sum())
    log["observed_rows"] = int(grid["is_observed"].sum())
    return grid, log


# --- CPS school calendar --------------------------------------------------
# Source: the official Chicago Public Schools (CPS) family / academic
# calendar for each school year, published by CPS (cps.edu) and adopted
# by the Board of Education (cpsboe.org) BEFORE the school year starts.
# Per-year PDFs were read directly (cps.edu globalassets calendar pages
# for 2024-25 / 2025-26; Board-adopted calendars and CPS school-site
# mirrors for earlier years). Every date below traces to one of those
# published calendars — nothing here is inferred or guessed.
#
# Per year: first/last K-12 instructional day, the three multi-day
# vacations (Thanksgiving / winter / spring), the single holidays CPS
# observes that year, and `extra` single non-attendance days (school
# improvement days, professional-development days, combined
# parent-teacher conference days, Election Days, Vaccine Awareness Day).
# Parent-teacher conference days that fall on DIFFERENT days for
# elementary vs high schools are recorded in `split_pt` (per year) but
# do NOT clear the flag: on those days half the district is in session,
# so the district-wide flag stays in-session. This is also why the
# per-year in-session counts below exceed the "student attendance days"
# totals published in the CPS calendars by exactly the number of split
# pairs: the published total is PER STUDENT (an elementary student
# misses the ES day, a high-school student the HS day), while this flag
# is district-wide (a day counts if EITHER level is in session).
# Teacher institute days before the first day / after the last day are
# omitted (outside the term they are summer anyway).
#
# LEAKAGE: the CPS calendar is published before the school year, so a
# SAME-DAY in-session flag is legitimate — it uses only information
# known in advance, never violation outcomes. This is the opposite of
# the lag / rolling features below, which MUST stay past-only (shifted)
# because they are built from the target itself.
#
# NOT in the published calendar, but encoded anyway with their own
# citations (CPS_EXTRA_CLOSURES): the two multi-day closures when
# classes were cancelled — the Oct 2019 CTU strike (11 school days,
# classes resumed Fri 2019-11-01) and the Jan 2022 CTU work stoppage
# (5 school days). Single-day closures of the same kind are in `extra`
# (2016-03-25 furlough day, 2016-04-01 one-day strike).
#
# COVID: buildings closed 2020-03-17, but remote learning ran to the
# published last day, so 2019-20 and 2020-21 follow the published
# calendar as usual (classes "in session", remotely). The flag tracks
# the calendar, not building occupancy.
#
# Coverage: school years 2014-15 through 2026-27 — the whole feature
# table (2014-07-01..2026-10-29) plus the 2026-27 tail. No school year
# in the table's range is unverified.
#
# AVAILABLE FOR THE NEXT RETRAIN (not the live model): `is_school_day`
# and `school_break` are written into red_light_features.parquet by
# this file, the same table train.py reads. The live model (RF v2,
# redunator_brain_v2.*) was trained before these columns existed, so
# the next retrain picks them up by adding "is_school_day" (and
# optionally "school_break") to FEATURES in train.py. Do NOT add them
# to any serving path — live predictions are unchanged by this change.
CPS_SCHOOL_YEARS = [
    # year, first, last,
    # thanksgiving (start, end), winter (start, end), spring (start, end),
    # holidays CPS observes that year, extra single non-attendance days,
    # split parent-teacher days (one level off; flag stays in-session).
    ("2014-15", "2014-09-02", "2015-06-19",  # last day revised 03.04.15 (was 06-16)
     ("2014-11-26", "2014-11-28"), ("2014-12-22", "2015-01-02"), ("2015-04-06", "2015-04-10"),
     ["2014-09-01", "2014-10-13", "2014-11-11", "2015-01-19", "2015-02-16", "2015-05-25"],
     ["2014-11-07", "2015-04-03"],  # school improvement days
     ["2014-11-12", "2014-11-13", "2015-04-15", "2015-04-16"]),
    ("2015-16", "2015-09-08", "2016-06-21",
     ("2015-11-25", "2015-11-27"), ("2015-12-21", "2016-01-01"), ("2016-04-18", "2016-04-22"),
     ["2015-09-07", "2015-10-12", "2015-11-11", "2016-01-18", "2016-02-15", "2016-05-30"],
     ["2015-11-13", "2016-02-05", "2016-03-25",  # SI, SI, furlough day
      "2016-04-01", "2016-04-08"],  # one-day CTU strike, SI
     ["2015-11-18", "2015-11-19", "2016-04-13", "2016-04-14"]),
    ("2016-17", "2016-09-06", "2017-06-20",
     ("2016-11-23", "2016-11-25"), ("2016-12-26", "2017-01-06"), ("2017-04-10", "2017-04-14"),
     ["2016-09-05", "2016-10-10", "2016-11-11", "2017-01-16", "2017-02-20", "2017-05-29"],
     ["2016-11-04", "2017-02-03", "2017-04-07"],  # school improvement days
     ["2016-11-09", "2016-11-10", "2017-04-19", "2017-04-20"]),
    ("2017-18", "2017-09-05", "2018-06-18",
     ("2017-11-22", "2017-11-24"), ("2017-12-25", "2018-01-05"), ("2018-03-26", "2018-03-30"),
     ["2017-09-04", "2017-10-09", "2018-01-15", "2018-02-19", "2018-05-28"],  # NO Veterans Day
     ["2017-11-03", "2018-02-02", "2018-04-13"],  # school improvement days
     ["2017-11-15", "2017-11-16", "2018-04-18", "2018-04-19"]),
    ("2018-19", "2018-09-04", "2019-06-18",
     ("2018-11-21", "2018-11-23"), ("2018-12-24", "2019-01-04"), ("2019-04-15", "2019-04-19"),
     ["2018-09-03", "2018-10-08", "2018-11-12", "2019-01-21", "2019-02-18", "2019-05-27"],
     ["2018-11-02", "2019-02-01", "2019-04-05"],  # school improvement days
     ["2018-11-14", "2018-11-15", "2019-04-10", "2019-04-11"]),
    ("2019-20", "2019-09-03", "2020-06-18",  # AMENDED calendar (strike make-up days)
     ("2019-11-28", "2019-11-29"), ("2019-12-23", "2020-01-01"), ("2020-04-06", "2020-04-10"),
     ["2019-09-02", "2019-10-14", "2019-11-11", "2020-01-20", "2020-02-17", "2020-05-25"],
     ["2019-11-08", "2020-01-31", "2020-04-17"],  # school improvement days
     ["2019-11-13", "2019-11-14", "2020-04-22", "2020-04-23"]),
    # NOTE 2019-11-27 and 2020-01-02/03 are IN session: strike make-up days.
    ("2020-21", "2020-09-08", "2021-06-22",  # AMENDED calendar; remote learning all year
     ("2020-11-25", "2020-11-27"), ("2020-12-21", "2021-01-01"), ("2021-03-29", "2021-04-02"),
     ["2020-09-07", "2020-10-12", "2020-11-11", "2021-01-18", "2021-02-15", "2021-05-31"],
     ["2020-11-03", "2020-11-06", "2021-02-05", "2021-04-16"],  # Election Day, SI x3
     ["2020-11-18", "2020-11-19", "2021-04-21", "2021-04-22"]),
    ("2021-22", "2021-08-30", "2022-06-14",  # AMENDED calendar (Vaccine Awareness Day)
     ("2021-11-24", "2021-11-26"), ("2021-12-20", "2021-12-31"), ("2022-04-11", "2022-04-15"),
     ["2021-09-06", "2021-10-11", "2021-11-11", "2022-01-17", "2022-02-21", "2022-05-30"],
     ["2021-11-05", "2021-11-12", "2022-01-28", "2022-04-08"],  # SI, Vaccine Awareness Day, SI x2
     ["2021-11-17", "2021-11-18", "2022-04-20", "2022-04-21"]),
    ("2022-23", "2022-08-22", "2023-06-07",
     ("2022-11-22", "2022-11-25"), ("2022-12-26", "2023-01-06"), ("2023-04-03", "2023-04-07"),
     ["2022-09-05", "2022-10-10", "2023-01-16", "2023-02-20", "2023-05-29"],  # NO Veterans Day
     ["2022-09-23", "2022-10-21", "2022-11-08", "2022-11-21",
      "2022-12-23", "2023-02-03", "2023-03-17", "2023-03-29"],  # PD, SI, Election, PT, SI, PD, SI, PT
     []),
    ("2023-24", "2023-08-21", "2024-06-06",  # AMENDED Dec 2023
     ("2023-11-20", "2023-11-24"), ("2023-12-25", "2024-01-05"), ("2024-03-25", "2024-03-29"),
     ["2023-09-04", "2023-10-09", "2023-11-10", "2024-01-15", "2024-02-19", "2024-05-27"],
     ["2023-09-22", "2023-10-26", "2023-10-27", "2023-12-22",
      "2024-02-09", "2024-04-01"],  # PD, PT, SI, SI, PD, SI
     ["2024-04-10", "2024-04-11"]),  # spring PT split (fall PT was combined)
    ("2024-25", "2024-08-26", "2025-06-12",
     ("2024-11-25", "2024-11-29"), ("2024-12-23", "2025-01-03"), ("2025-03-24", "2025-03-28"),
     ["2024-09-02", "2024-10-14", "2025-01-20", "2025-02-17", "2025-05-26"],  # NO Veterans Day
     ["2024-09-27", "2024-11-04", "2024-11-05", "2025-01-21",
      "2025-02-25", "2025-03-31", "2025-04-01", "2025-04-18"],  # PD, PT, Election, SI, PD, SI, PT, PD
     []),
    ("2025-26", "2025-08-18", "2026-06-04",
     ("2025-11-24", "2025-11-28"), ("2025-12-22", "2026-01-02"), ("2026-03-23", "2026-03-27"),
     ["2025-09-01", "2025-10-13", "2025-11-11", "2026-01-19", "2026-02-16", "2026-05-25"],
     ["2025-09-26", "2025-10-27", "2026-01-05", "2026-02-17",
      "2026-03-17", "2026-03-18", "2026-04-03"],  # PD, PT, PD, PD, PD, PT, PD
     []),
    ("2026-27", "2026-08-24", "2027-06-11",
     ("2026-11-23", "2026-11-27"), ("2026-12-21", "2027-01-01"), ("2027-03-22", "2027-03-26"),
     ["2026-09-07", "2026-10-12", "2027-01-18", "2027-02-15", "2027-05-31"],
     ["2026-09-25", "2026-11-02", "2026-11-03", "2026-11-11",
      "2027-01-04", "2027-01-29", "2027-02-23", "2027-04-06", "2027-04-12"],
     # PD, PT, Election Day, PD (Veterans Day), PD, PD, PD, PD, PT
     []),
]

# Multi-day closures NOT in the published calendar (see note above).
# CTU strike 2019: 11 school days, 2019-10-17..31, classes resumed 2019-11-01
# (AP / Chalkbeat 2019-10-31; CPS amended calendar + 5 make-up days).
# CTU work stoppage 2022: 5 school days, 2022-01-05..11, classes resumed 2022-01-12
# (CPS press release 2022-03-23: "five canceled school days").
CPS_EXTRA_CLOSURES = [("2019-10-17", "2019-10-31"),
                       ("2022-01-05", "2022-01-11")]

# school_break codes: 0 in session, 1 summer, 2 winter break,
# 3 spring break, 4 Thanksgiving break, 5 single non-attendance day,
# 6 weekend. Priority: summer > winter > spring > Thanksgiving >
# single-day > weekend > in session (a Saturday inside winter break
# reads as winter break, not weekend).
SCHOOL_BREAK_CODES = {"in_session": 0, "summer": 1, "winter": 2,
                      "spring": 3, "thanksgiving": 4, "single": 5,
                      "weekend": 6}


def cps_school_flags(dates: pd.Series) -> pd.DataFrame:
    """CPS school-calendar flags for each date (pure function of the date).

    Returns a DataFrame indexed by date with int8 `is_school_day`
    (1 = CPS classes in session) and `school_break` (see
    SCHOOL_BREAK_CODES). Depends ONLY on the published CPS calendar
    tables above — never on violation data — so it cannot leak.
    Dates outside every listed school year read as summer (code 1).
    """
    d = pd.DatetimeIndex(
        pd.to_datetime(pd.Series(dates.unique())).dt.normalize())
    code = pd.Series(SCHOOL_BREAK_CODES["summer"], index=d, dtype="int8")

    in_term = pd.Series(False, index=d)
    for _, first, last, *_ in CPS_SCHOOL_YEARS:
        in_term |= (d >= first) & (d <= last)
    code[in_term] = SCHOOL_BREAK_CODES["in_session"]

    for _, _, _, tg, win, spr, _, _, _ in CPS_SCHOOL_YEARS:
        for (start, end), name in ((tg, "thanksgiving"), (win, "winter"),
                                   (spr, "spring")):
            m = (d >= start) & (d <= end)
            code[m] = SCHOOL_BREAK_CODES[name]

    singles = set()
    for _, _, _, _, _, _, holidays, extra, _ in CPS_SCHOOL_YEARS:
        singles.update(holidays)
        singles.update(extra)
    code[d.isin(pd.to_datetime(sorted(singles)))] = SCHOOL_BREAK_CODES["single"]

    for start, end in CPS_EXTRA_CLOSURES:
        m = (d >= start) & (d <= end)
        code[m] = SCHOOL_BREAK_CODES["single"]

    weekend = d.day_of_week >= 5
    code[weekend & (code == SCHOOL_BREAK_CODES["in_session"])] = \
        SCHOOL_BREAK_CODES["weekend"]

    out = pd.DataFrame({
        "is_school_day": (code == SCHOOL_BREAK_CODES["in_session"]).astype("int8"),
        "school_break": code.astype("int8"),
    }, index=d)
    return out


# --- step 3: features -------------------------------------------------------
def add_features(grid: pd.DataFrame, identity: pd.DataFrame) -> pd.DataFrame:
    grid = grid.merge(identity, on="camera_id", how="left")
    d = grid["date"]
    grid["dow"] = d.dt.day_of_week.astype("int8")          # 0 = Monday
    grid["month"] = d.dt.month.astype("int8")
    grid["year"] = d.dt.year.astype("int16")
    grid["season"] = d.dt.month.map(SEASON_OF_MONTH).astype("int8")
    grid["is_weekend"] = (grid["dow"] >= 5).astype("int8")
    grid["day_of_year"] = d.dt.day_of_year.astype("int16")

    us_holidays = holidays.US(years=range(2014, 2027))
    uniq = pd.Series(grid["date"].unique())
    hol_lookup = {d: (us_holidays.get(d.date()) or "")
                  for d in uniq}
    grid["holiday_name"] = grid["date"].map(hol_lookup)
    grid["is_holiday"] = (grid["holiday_name"] != "").astype("int8")

    # CPS school calendar — same-day flags, leakage-free by construction
    # (published before the school year; see the CPS_SCHOOL_YEARS note).
    # Available for the NEXT retrain, not the live model: add
    # "is_school_day" (and optionally "school_break") to FEATURES in
    # train.py when retraining; live predictions are untouched.
    flags = cps_school_flags(grid["date"])
    grid["is_school_day"] = grid["date"].map(flags["is_school_day"]).astype("int8")
    grid["school_break"] = grid["date"].map(flags["school_break"]).astype("int8")

    grid = grid.sort_values(["camera_id", "date"]).reset_index(drop=True)
    # Lags / rolling means are computed WITHIN each (camera, segment):
    # a segment's first day must NOT inherit a lag from the previous
    # segment (which ended > 90 days earlier).
    g = grid.groupby(["camera_id", "segment_id"], sort=False)
    first_seen = grid.groupby("camera_id")["date"].transform("min")
    grid["days_since_first"] = (grid["date"] - first_seen).dt.days.astype("int32")

    # Lags / rolling means — shifted so ONLY past days are used.
    v = grid["violations"]
    grid["lag_1d"] = g["violations"].shift(1)
    grid["roll_mean_7d"] = (g["violations"]
                            .transform(lambda s: s.shift(1).rolling(7, min_periods=1).mean()))
    grid["roll_mean_30d"] = (g["violations"]
                             .transform(lambda s: s.shift(1).rolling(30, min_periods=1).mean()))
    grid["lag_1d"] = grid["lag_1d"].astype("float32")
    grid["roll_mean_7d"] = grid["roll_mean_7d"].astype("float32")
    grid["roll_mean_30d"] = grid["roll_mean_30d"].astype("float32")

    # Camera aggregates over the PRE-TEST period only (before 2026-08-01),
    # so the train worker can use them without leaking the test window.
    pre = grid.loc[grid["date"] < TEST_START]
    agg = (pre.groupby("camera_id")["violations"]
           .agg(["mean", "std", "count"])
           .rename(columns={"mean": "cam_mean_pre_test",
                            "std": "cam_std_pre_test",
                            "count": "cam_n_days_pre_test"}))
    grid = grid.merge(agg, on="camera_id", how="left")
    grid["cam_mean_pre_test"] = grid["cam_mean_pre_test"].astype("float32")
    grid["cam_std_pre_test"] = grid["cam_std_pre_test"].astype("float32")
    grid["cam_n_days_pre_test"] = grid["cam_n_days_pre_test"].astype("Int32")
    return grid


# --- speed validation (context only) ---------------------------------------
def validate_speed() -> dict:
    sp = pd.read_csv(SPEED_CSV, usecols=list(SPEED_COLS),
                     parse_dates=["violation_date"])
    sp = sp.rename(columns=SPEED_COLS)
    log = {"raw_rows": len(sp),
           "date_min": str(sp["violation_date"].min().date()),
           "date_max": str(sp["violation_date"].max().date()),
           "distinct_cameras": int(sp["camera_id"].nunique()),
           "null_camera_rows": int(sp["camera_id"].isna().sum())}
    sp = sp.dropna(subset=["camera_id"])
    g = sp.groupby(["camera_id", "violation_date"])["violations"].agg(["count", "nunique"])
    dup = g[g["count"] > 1]
    log["duplicate_pairs"] = int(len(dup))
    log["conflicting_pairs"] = int((dup["nunique"] > 1).sum())
    log["violations_mean"] = round(float(sp["violations"].mean()), 2)
    log["violations_max"] = int(sp["violations"].max())
    return log


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true",
                    help="print a verification block after building")
    args = ap.parse_args()

    df, log1 = load_red_light()
    identity = df[["camera_id", "intersection", "latitude", "longitude"]].drop_duplicates("camera_id")
    grid, log2 = expand_grid(df[["camera_id", "violation_date", "violations"]])
    feats = add_features(grid, identity)
    speed_log = validate_speed()

    cols = ["camera_id", "segment_id", "date", "violations", "is_observed",
            "intersection", "latitude", "longitude",
            "dow", "month", "year", "season", "day_of_year",
            "is_weekend", "is_holiday", "holiday_name",
            "is_school_day", "school_break",
            "days_since_first", "lag_1d", "roll_mean_7d", "roll_mean_30d",
            "cam_mean_pre_test", "cam_std_pre_test", "cam_n_days_pre_test"]
    feats = feats[cols]

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    feats.to_parquet(OUT_PATH, index=False)
    print(f"wrote {OUT_PATH}  rows={len(feats):,}  cols={len(feats.columns)}")

    if args.check:
        print("\n--- verification ---")
        print(f"date range: {feats['date'].min().date()} -> {feats['date'].max().date()}")
        print(f"rows: {len(feats):,}  cameras: {feats['camera_id'].nunique()}")
        print(f"test rows (>= 2026-08-01): {(feats['date'] >= TEST_START).sum():,} "
              f"across {feats.loc[feats['date'] >= TEST_START, 'camera_id'].nunique()} cameras")
        print(f"violations: mean={feats['violations'].mean():.3f} "
              f"max={feats['violations'].max()} zeros={int((feats['violations'] == 0).sum()):,}")
        print(f"lag_1d NaN (segment starts): {int(feats['lag_1d'].isna().sum())}")
        print(f"cam aggregates NaN (no pre-test history): "
              f"{int(feats['cam_mean_pre_test'].isna().sum())} rows, "
              f"{feats.loc[feats['cam_mean_pre_test'].isna(), 'camera_id'].nunique()} cameras")
        print(f"lat/lon NaN rows: {int(feats['latitude'].isna().sum())} "
              f"({feats.loc[feats['latitude'].isna(), 'camera_id'].nunique()} cameras)")
        print(f"holiday days flagged: {int(feats['is_holiday'].sum())}")
        print(f"school days flagged: {int(feats['is_school_day'].sum())} "
              f"of {len(feats):,} rows; school_break counts: "
              f"{feats['school_break'].value_counts().sort_index().to_dict()}")
        print(f"load log: {log1}")
        print(f"grid log: {log2}")
        print(f"speed validation: {speed_log}")


if __name__ == "__main__":
    main()
