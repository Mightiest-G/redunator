#!/usr/bin/env python3
"""Redunator Phase 3.2 — TOMTOM LIVE-TRAFFIC DELTA (Track 1).

Turns the live ``tomtom-flow`` signal (TomTom Traffic Flow API,
flowSegmentData — currentSpeed / freeFlowSpeed for the road segment
nearest one Chicago Loop point) into a multiplier on the CURRENT hour
of a ``predict_hourly`` camera-day, in the same pattern as the weather
delta in ``live_adjust.py``. This module is deliberately standalone:
``live_adjust.py`` is shared with the events track, so the wiring
into ``adjust_current_hour`` lives in WORK-TRACK1-INTEGRATION.md as
an exact patch for the coordinator to apply — nothing here edits it.

The decision record (verified against the code, not assumed)
-----------------------------------------------------------
Baseline traffic terms — the baseline ALREADY embeds traffic, so the
live factor MUST be a DELTA against what the baseline assumed,
exactly like weather:

* Profile path (the live-date path — the Poisson model is unavailable
  after 2026-10-29, so ``predict_hourly`` falls back to profile):
  ``hourly_risk.predict_hourly`` multiplies by
  ``hm.slowness_multipliers_for_day`` (default on) — the TYPICAL
  slowness shape for the camera's community area / day type / hour,
  from static 2023-01-01 -> 2026-07-31 taxi+TNP trip-speed profiles
  (``hourly_model.slowness_multipliers_for_day``). It also multiplies
  by ``hm.congestion_multipliers_for_day`` — but that term is all
  1.0 after 2026-04-30 because the Chicago Traffic Tracker feed is
  dead. So on a live date the baseline embeds the TYPICAL congestion
  level for the hour, and nothing live.
* Model path: the Poisson model takes ``speed_ratio`` as a learned
  feature (``hourly_model.POISSON_FEATURES``) — there is no separable
  "expected" traffic multiplier to take a delta against, so, like
  weather, the TomTom adjustment is NOT applied on the model path.

The delta is therefore "how much slower/faster than TYPICAL for this
hour is traffic right now", measured so that a perfectly typical hour
gives a factor of exactly 1.0 (no double-count of the typical shape
the slowness term already carries):

    r_live = live_current_speed / live_free_flow_speed   (TomTom, Loop)
    r_typ  = typical_speed[hour] / free_flow_profile     (trip profiles)
    factor = 1 + (r_typ - r_live) / r_typ,  clipped to [0.80, 1.25]

``typical_speed[hour]`` is the trip-profile mean speed for the hour
and ``free_flow_profile`` is the 90th percentile of the 24 hourly
mean speeds for the same area/day type — the same free-flow
definition ``hourly_model`` already uses for its congestion shares
("free-flow ff = 90th percentile of s[h]"). The clip [0.80, 1.25] is
``hourly_model``'s congestion-multiplier clip (``CONG_MULT_MIN`` /
``CONG_MULT_MAX``) — the same range as the weather clip [1/1.25,
1.25], so the total move the adjustment can make on the current hour
stays inside the bound ``live_adjust`` already documents.

Why ratios, not absolute speeds (verified live 2026-12-03 ~02:00 CST):
the TomTom Loop point returned current 10.56 mph / free-flow 10.56
mph — a slow downtown segment — while the Loop trip-profile mean for
that hour is 30.2 mph. Comparing absolute speeds would give
1 + (30.2 - 10.56)/30.2 = 1.65 -> clipped to the 1.25 maximum on a
perfectly free-flowing 2 am hour: a systematic false alarm. Each
side is therefore normalised by its OWN free-flow speed, which
cancels the level difference between a TomTom segment speed and an
area trip-mean speed. On that same 2 am fetch the ratio factor is
1 + (0.891 - 1.0)/0.891 = 0.878: the segment is at free flow while
typical for the hour is 89% of free flow, so the hour is slightly
less risky than the baseline's typical shape assumes.

"Typical" is the LOOP's typical (community area 32), not the
camera's area and not citywide: the live point IS in the Loop, so
its deviation must be measured against the Loop's own typical for
the hour — on a perfectly typical rush hour the Loop is slow in
absolute terms, and only the Loop-typical reference makes that read
as factor 1.0. The factor is therefore a single citywide deviation
measured at the Loop and applied to the camera's current hour; the
camera's own per-area typical shape stays in the baseline untouched.
That is the honest limit of a one-point signal: it cannot see a jam
on the camera's own street. (Per-camera live speeds are the batch
job — ``traffic_flow.TomTomFlowProvider`` — not this module.)

Failure behaviour: every entry point here returns factor 1.0 with a
``reason`` in the detail dict when the signal is stale, errored,
closed-road, low-confidence, or missing speeds — it never raises
into the risk path and never invents a value. The caller
(``live_adjust``) lists such signals in ``signals_dropped_stale``
and degrades to the unadjusted baseline.

Honesty: source data is DAILY counts only; hourly numbers are proxy
estimates (``estimate=True``). This multiplier acts on estimates —
it is a planning adjustment, never a measured true label.
"""

from __future__ import annotations

from datetime import datetime

import numpy as np

import hourly_model as hm
from live_signals import LiveSignal, is_stale

# --- module constants (no magic numbers) ---------------------------------
# Clip: hourly_model's congestion-multiplier clip. The weather clip in
# live_adjust is [1/1.25, 1.25] = [0.80, 1.25] — the same range.
TOMTOM_FACTOR_MIN = hm.CONG_MULT_MIN  # 0.80
TOMTOM_FACTOR_MAX = hm.CONG_MULT_MAX  # 1.25

# Community area of the TomTom live point (Chicago Loop, 41.8781,
# -87.6298) — the area whose trip-speed profile defines "typical"
# for the live measurement. Falls back to the citywide profile
# (area 0) if the Loop rows are ever missing.
TOMTOM_POINT_AREA = 32

# Free-flow definition for the profile side: 90th percentile of the
# 24 hourly mean speeds, mirroring hourly_model's congestion-share
# construction ("free-flow ff = 90th percentile of s[h]").
FREE_FLOW_PERCENTILE = 90

# TomTom confidence below this means the segment estimate is more
# guess than measurement; the signal is dropped, not consumed.
# A missing confidence field is NOT penalised (treated as usable).
MIN_CONFIDENCE = 0.5


def live_speed_ratio(current_mph: float | None,
                     free_flow_mph: float | None) -> float | None:
    """Live speed as a fraction of free-flow speed (0..~1, may exceed 1).

    Returns None when either speed is missing or the free-flow speed
    is not positive (no usable ratio exists). ``current`` above
    free-flow is allowed — it just means faster than free flow.
    """
    if current_mph is None or free_flow_mph is None:
        return None
    try:
        cur = float(current_mph)
        ff = float(free_flow_mph)
    except (TypeError, ValueError):
        return None
    if ff <= 0 or cur < 0:
        return None
    return cur / ff


def expected_speed_ratio(date, hour: int,
                         area: int = TOMTOM_POINT_AREA) -> dict:
    """Typical speed ratio for (area, day type, hour) from trip profiles.

    ``typical_speed[hour]`` / ``free_flow_profile`` where free-flow is
    the 90th percentile of the 24 hourly mean speeds for the same
    area/day type. Falls back to the citywide profile (area 0) when
    the requested area has no complete 24-hour row set. Raises
    ValueError when no usable profile exists at all (caller converts
    that to factor 1.0 + reason — see ``tomtom_delta_factor``).
    """
    df = hm.load_speed_profiles()
    dt = hm.day_type_for_date(date)
    sub = df[(df["area"] == int(area)) & (df["day_type"] == dt)] \
        .sort_values("hour")
    used_area = int(area)
    if len(sub) != 24:
        sub = df[(df["area"] == hm.CITYWIDE_AREA)
                 & (df["day_type"] == dt)].sort_values("hour")
        used_area = hm.CITYWIDE_AREA
    if len(sub) != 24:
        raise ValueError(
            f"no complete speed profile for area {area} / citywide, "
            f"day_type {dt!r}")
    speeds = sub["mean_speed_mph"].to_numpy(dtype=float)
    ff = float(np.percentile(speeds, FREE_FLOW_PERCENTILE))
    typ = float(speeds[int(hour)])
    if ff <= 0 or typ <= 0:
        raise ValueError(
            f"non-positive profile speed for area {used_area}, "
            f"day_type {dt!r}, hour {hour}")
    return {
        "ratio": typ / ff,
        "typical_speed_mph": typ,
        "free_flow_speed_mph": ff,
        "area": used_area,
        "day_type": dt,
    }


def tomtom_delta_factor(current_mph: float | None,
                        free_flow_mph: float | None,
                        date, hour: int,
                        confidence: float | None = None,
                        road_closure: bool = False) -> tuple[float, dict]:
    """Delta factor for one hour from live TomTom speeds.

    ``factor = 1 + (r_typ - r_live) / r_typ``, clipped to
    [TOMTOM_FACTOR_MIN, TOMTOM_FACTOR_MAX]. Exactly 1.0 when live
    traffic matches typical for the hour (no double-count of the
    baseline's slowness term). Returns (factor, detail); on any
    unusable input the factor is 1.0 and ``detail["reason"]`` says
    why — never raises.
    """
    detail: dict = {
        "live_current_speed_mph": current_mph,
        "live_free_flow_speed_mph": free_flow_mph,
        "confidence": confidence,
        "road_closure": bool(road_closure),
        "live_ratio": None,
        "expected_ratio": None,
        "expected_typical_speed_mph": None,
        "expected_free_flow_speed_mph": None,
        "expected_area": None,
        "expected_day_type": None,
        "reason": None,
    }
    if road_closure:
        detail["reason"] = (
            "tomtom-flow reports road_closure on the Loop segment — "
            "its speeds say nothing about network traffic; signal "
            "dropped, factor 1.0.")
        return 1.0, detail
    if confidence is not None:
        try:
            if float(confidence) < MIN_CONFIDENCE:
                detail["reason"] = (
                    f"tomtom-flow confidence {confidence} is below "
                    f"MIN_CONFIDENCE {MIN_CONFIDENCE}; signal "
                    "dropped, factor 1.0.")
                return 1.0, detail
        except (TypeError, ValueError):
            pass  # unparseable confidence is not penalised
    r_live = live_speed_ratio(current_mph, free_flow_mph)
    if r_live is None:
        detail["reason"] = (
            "tomtom-flow has no usable current/free-flow speeds "
            f"(current={current_mph}, free_flow={free_flow_mph}); "
            "signal dropped, factor 1.0.")
        return 1.0, detail
    detail["live_ratio"] = round(r_live, 4)
    try:
        exp = expected_speed_ratio(date, hour)
    except Exception as e:  # noqa: BLE001 - degraded, never raised
        detail["reason"] = (
            f"expected speed ratio unavailable ({e}); factor 1.0.")
        return 1.0, detail
    r_typ = exp["ratio"]
    detail["expected_ratio"] = round(r_typ, 4)
    detail["expected_typical_speed_mph"] = round(
        exp["typical_speed_mph"], 2)
    detail["expected_free_flow_speed_mph"] = round(
        exp["free_flow_speed_mph"], 2)
    detail["expected_area"] = exp["area"]
    detail["expected_day_type"] = exp["day_type"]
    if r_typ <= 0:
        detail["reason"] = (
            f"expected speed ratio is not positive ({r_typ}); "
            "factor 1.0.")
        return 1.0, detail
    raw = 1.0 + (r_typ - r_live) / r_typ
    factor = float(min(max(raw, TOMTOM_FACTOR_MIN), TOMTOM_FACTOR_MAX))
    if factor != raw:
        detail["reason"] = (
            f"raw factor {raw:.3f} clipped to [{TOMTOM_FACTOR_MIN}, "
            f"{TOMTOM_FACTOR_MAX}].")
    return factor, detail


def tomtom_from_signal(signal: LiveSignal | None, date, hour: int,
                       now: datetime | None = None) -> tuple[float, dict]:
    """Delta factor from a collected ``tomtom-flow`` LiveSignal.

    Freshness is re-checked here with ``is_stale`` (defence in depth
    — the caller partitions signals first). A missing, stale, or
    errored signal returns (1.0, detail with reason); the values are
    read from ``signal.values`` exactly as ``TomTomFlowProvider``
    writes them (``current_speed_mph`` / ``free_flow_speed_mph`` /
    ``confidence`` / ``road_closure``). Never raises.
    """
    detail: dict = {
        "source": "tomtom-flow",
        "live_current_speed_mph": None,
        "live_free_flow_speed_mph": None,
        "confidence": None,
        "road_closure": None,
        "live_ratio": None,
        "expected_ratio": None,
        "expected_typical_speed_mph": None,
        "expected_free_flow_speed_mph": None,
        "expected_area": None,
        "expected_day_type": None,
        "reason": None,
    }
    if signal is None:
        detail["reason"] = "no tomtom-flow signal collected."
        return 1.0, detail
    detail["fetched_at"] = signal.fetched_at.isoformat()
    detail["as_of"] = signal.as_of.isoformat()
    if signal.error is not None:
        detail["reason"] = f"tomtom-flow error: {signal.error}"
        return 1.0, detail
    if is_stale(signal, now):
        detail["reason"] = (
            "tomtom-flow is stale (older than its "
            f"{signal.max_age_seconds}s max age).")
        return 1.0, detail
    vals = signal.values or {}
    factor, sub = tomtom_delta_factor(
        vals.get("current_speed_mph"), vals.get("free_flow_speed_mph"),
        date, hour, confidence=vals.get("confidence"),
        road_closure=bool(vals.get("road_closure", False)))
    detail.update({k: v for k, v in sub.items() if k != "reason"})
    detail["reason"] = sub.get("reason")
    return factor, detail


if __name__ == "__main__":
    import json
    import sys

    from live_signals import collect_live_signals

    date = sys.argv[1] if len(sys.argv) > 1 else "2026-12-03"
    hour = int(sys.argv[2]) if len(sys.argv) > 2 else 2
    signals = collect_live_signals(["tomtom-flow"])
    f, d = tomtom_from_signal(signals.get("tomtom-flow"), date, hour)
    print(json.dumps({"factor": f, "detail": d}, indent=2))
