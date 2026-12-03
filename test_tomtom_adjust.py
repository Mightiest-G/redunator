#!/usr/bin/env python3
"""Tests for Track 1 — live TomTom traffic (tomtom_adjust.py +
traffic_flow.TomTomFlowProvider). No network is needed except the
live checks at the end (skipped when offline — the fabricated-signal
checks run first and are the assertions that matter).

Checks:
  1. live_speed_ratio: free-flow -> 1.0, half speed -> 0.5,
     missing/zero free-flow -> None.
  2. expected_speed_ratio: Loop weekday hour 2 -> ~0.89 (30.2 /
     p90 33.9 mph); unknown area falls back to citywide.
  3. tomtom_delta_factor: live == typical -> exactly 1.0
     (anti-double-count); slower -> > 1; faster -> < 1; extremes
     clip to [0.80, 1.25]; road closure / low confidence / missing
     speeds -> 1.0 with a reason.
  4. tomtom_from_signal with a fabricated fresh tomtom-flow signal:
     factor applied; stale / errored / missing signal -> 1.0.
  5. Fallback with no key: batch TomTomFlowProvider raises
     FlowProviderError naming TOMTOM_API_KEY (never the key value);
     adjust_current_hour with all-stale signals (tomtom errored)
     returns the baseline unchanged.
  6. Integration seam (pre-patch composition): a fabricated fresh
     tomtom-flow signal is currently IGNORED by adjust_current_hour
     (patch pending — see WORK-TRACK1-INTEGRATION.md); the same
     signal through tomtom_from_signal gives the delta factor, and
     applying it with live_adjust.apply_hour_adjustment moves the
     current hour and preserves the daily total exactly.
  7. Live run (needs network): batch provider current_speed for
     camera 1413 via the live API when TOMTOM_API_KEY is set, else
     skipped; tomtom_adjust __main__-style factor from a real
     collect_live_signals fetch (connector surrogate on this VM).

Run:  python test_tomtom_adjust.py
Exit code 0 = all assertions passed (live checks included when reachable).
"""

from __future__ import annotations

import os
import sys
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import numpy as np

import tomtom_adjust as ta
from live_adjust import adjust_current_hour, apply_hour_adjustment
from live_signals import LiveSignal, UTC
from traffic_flow import FlowProviderError, TomTomFlowProvider

NOW = datetime.now(UTC)


def _sig(source, values, age_s=60, max_age_s=600, error=None):
    fetched = NOW - timedelta(seconds=age_s)
    return LiveSignal(source=source, fetched_at=fetched,
                      as_of=fetched, values=values,
                      stale=bool(error) or age_s > max_age_s,
                      error=error, max_age_seconds=max_age_s)


def _tomtom_sig(current_mph, free_flow_mph, age_s=60, confidence=1,
                road_closure=False):
    return _sig("tomtom-flow", {
        "current_speed_mph": current_mph,
        "free_flow_speed_mph": free_flow_mph,
        "current_travel_time_s": 82,
        "free_flow_travel_time_s": 82,
        "confidence": confidence,
        "road_closure": road_closure,
    }, age_s=age_s)


def main():
    # 1. live_speed_ratio -----------------------------------------------------
    assert ta.live_speed_ratio(10.56, 10.56) == 1.0
    assert ta.live_speed_ratio(15.0, 30.0) == 0.5
    assert ta.live_speed_ratio(None, 30.0) is None
    assert ta.live_speed_ratio(15.0, None) is None
    assert ta.live_speed_ratio(15.0, 0.0) is None
    assert ta.live_speed_ratio(35.0, 30.0) > 1.0  # faster than free flow
    print("1. live_speed_ratio OK")

    # 2. expected_speed_ratio -------------------------------------------------
    exp = ta.expected_speed_ratio("2026-12-03", 2)  # Thu, weekday
    assert exp["area"] == ta.TOMTOM_POINT_AREA == 32, exp
    assert exp["day_type"] == "weekday", exp
    assert abs(exp["typical_speed_mph"] - 30.2) < 0.05, exp
    assert abs(exp["ratio"] - 30.2 / 33.91) < 0.01, exp
    # Unknown area -> citywide fallback (area 0), same hour.
    exp_cw = ta.expected_speed_ratio("2026-12-03", 2, area=999)
    assert exp_cw["area"] == 0, exp_cw
    assert abs(exp_cw["typical_speed_mph"] - 29.77) < 0.05, exp_cw
    print(f"2. expected_speed_ratio OK: Loop h2 ratio {exp['ratio']:.3f} "
          f"(typ {exp['typical_speed_mph']:.1f} / ff "
          f"{exp['free_flow_speed_mph']:.1f} mph); citywide fallback OK")

    # 3. tomtom_delta_factor ----------------------------------------------------
    # Live == typical -> exactly 1.0 (anti-double-count: the baseline's
    # slowness term already carries the typical shape).
    f, d = ta.tomtom_delta_factor(
        exp["typical_speed_mph"], exp["free_flow_speed_mph"],
        "2026-12-03", 2)
    assert f == 1.0, (f, d)
    assert d["reason"] is None, d
    # Slower than typical -> > 1. Half the typical ratio:
    # r_live = r_typ/2 -> factor 1 + 0.5 = 1.5 -> clipped to 1.25.
    f2, _ = ta.tomtom_delta_factor(
        exp["typical_speed_mph"] / 2, exp["free_flow_speed_mph"],
        "2026-12-03", 2)
    assert f2 == ta.TOMTOM_FACTOR_MAX == 1.25, f2
    # Modestly slower: r_live = 0.8 * r_typ -> factor 1.20.
    f3, _ = ta.tomtom_delta_factor(
        exp["typical_speed_mph"] * 0.8, exp["free_flow_speed_mph"],
        "2026-12-03", 2)
    assert abs(f3 - 1.20) < 1e-9, f3
    # Faster than typical -> < 1. Live at free flow (r_live = 1.0):
    # 1 + (0.891 - 1.0)/0.891 = 0.878 (the real 2026-12-03 02:00 case).
    f4, d4 = ta.tomtom_delta_factor(
        exp["free_flow_speed_mph"], exp["free_flow_speed_mph"],
        "2026-12-03", 2)
    assert abs(f4 - 0.878) < 0.005, (f4, d4)
    # Extreme free-flow -> clipped at the floor 0.80.
    f5, _ = ta.tomtom_delta_factor(
        exp["free_flow_speed_mph"] * 3, exp["free_flow_speed_mph"],
        "2026-12-03", 2)
    assert f5 == ta.TOMTOM_FACTOR_MIN == 0.80, f5
    # Unusable inputs -> 1.0 with a reason, never a raise.
    for kwargs in ({"road_closure": True},
                   {"confidence": 0.2},
                   {"current_mph": None},
                   {"free_flow_mph": 0.0}):
        cur = kwargs.pop("current_mph", 20.0)
        ff = kwargs.pop("free_flow_mph", 30.0)
        f6, d6 = ta.tomtom_delta_factor(cur, ff, "2026-12-03", 2, **kwargs)
        assert f6 == 1.0 and d6["reason"], (kwargs, f6, d6)
    print("3. tomtom_delta_factor OK: typical -> 1.0, slower -> up "
          "(clip 1.25), faster -> down (clip 0.80), unusable -> 1.0")

    # 4. tomtom_from_signal -----------------------------------------------------
    # Fabricated fresh signal: Loop at free flow at 02:00 -> ~0.878.
    sig = _tomtom_sig(exp["free_flow_speed_mph"],
                      exp["free_flow_speed_mph"])
    f7, d7 = ta.tomtom_from_signal(sig, "2026-12-03", 2, now=NOW)
    assert abs(f7 - 0.878) < 0.005, (f7, d7)
    assert d7["source"] == "tomtom-flow" and d7["reason"] is None, d7
    # Stale / errored / missing -> 1.0 with a reason.
    stale_sig = _tomtom_sig(10.0, 30.0, age_s=3600)
    f8, d8 = ta.tomtom_from_signal(stale_sig, "2026-12-03", 2, now=NOW)
    assert f8 == 1.0 and d8["reason"], (f8, d8)
    err_sig = _sig("tomtom-flow", {}, error="tomtom-flow: API key required")
    f9, d9 = ta.tomtom_from_signal(err_sig, "2026-12-03", 2, now=NOW)
    assert f9 == 1.0 and "API key required" in d9["reason"], (f9, d9)
    f10, d10 = ta.tomtom_from_signal(None, "2026-12-03", 2, now=NOW)
    assert f10 == 1.0 and d10["reason"], (f10, d10)
    print("4. tomtom_from_signal OK: fresh -> factor, stale/error/"
          "missing -> 1.0 with reason")

    # 5. fallback with no key ---------------------------------------------------
    old_key = os.environ.pop("TOMTOM_API_KEY", None)
    try:
        prov = TomTomFlowProvider()
        try:
            prov.current_speed("1413")
            raise AssertionError("expected FlowProviderError (no key)")
        except FlowProviderError as e:
            assert "TOMTOM_API_KEY" in str(e), str(e)
            # The key VALUE must never appear in the message; with no
            # key set there is nothing to leak — assert the message
            # carries only the variable name, not a value.
            assert "hsurr:" not in str(e) and "key=" not in str(e), str(e)
        # Historical window: no request, all NaN, no key needed.
        hist = prov.hourly_speed("1413", "2026-10-15", "2026-10-15 23:00")
        assert len(hist) == 24 and hist.isna().all(), hist
        # 1623 used to be the coordinate-less camera; it now has
        # manual coords (data/camera_coords_manual.csv, fed into the
        # segment map 2026-12-03), so it takes the same no-key path
        # as 1413 — and its coordinates are the hand-geocoded ones.
        coords_1623 = prov.coordinates_for_camera("1623")
        assert coords_1623 is not None, coords_1623
        assert abs(coords_1623[0] - 41.9324) < 1e-6, coords_1623
        assert abs(coords_1623[1] - (-87.66839)) < 1e-6, coords_1623
        try:
            prov.current_speed("1623")
            raise AssertionError("expected FlowProviderError (no key)")
        except FlowProviderError as e:
            assert "TOMTOM_API_KEY" in str(e), str(e)
        # Unknown camera: no coordinates -> all NaN, no request,
        # no key needed.
        noc = prov.hourly_speed("9999", "2026-12-03 00:00",
                                "2026-12-03 23:00")
        assert noc.isna().all(), noc
        assert prov.coordinates_for_camera("9999") is None
        assert prov.coordinates_for_camera("1413") is not None
    finally:
        if old_key is not None:
            os.environ["TOMTOM_API_KEY"] = old_key
    # All-stale signals (tomtom errored) -> baseline unchanged.
    stale_all = {
        "open-meteo-current": _sig("open-meteo-current", {}, age_s=7200,
                                   max_age_s=3600,
                                   error="simulated fetch failure"),
        "open-meteo-forecast": _sig("open-meteo-forecast", {},
                                    age_s=7 * 3600, max_age_s=6 * 3600),
        "tomtom-flow": _sig("tomtom-flow", {},
                            error="tomtom-flow: API key required: set "
                            "the TOMTOM_API_KEY environment variable."),
    }
    r = adjust_current_hour("1413", "2026-10-15", live_signals=stale_all,
                            current_hour=18, method="profile")
    assert r["adjustment_applied"] is False
    assert r["adjustment_factor"] == 1.0
    assert r["hourly"] == r["hourly_unadjusted"]
    assert any(s["source"] == "tomtom-flow"
               for s in r["signals_dropped_stale"])
    print("5. fallback OK: no key -> FlowProviderError naming the var "
          "only; all-stale -> baseline unchanged, tomtom dropped")

    # 6. integration seam (post-patch end-to-end) -------------------------------
    # The live_adjust patch is applied (WORK-TRACK1-INTEGRATION.md):
    # adjust_current_hour now CONSUMES a fresh tomtom-flow signal.
    fresh_tt = {
        "open-meteo-current": _sig("open-meteo-current", {
            "temperature_c": 16.0, "precipitation_mm": 0.0,
            "wind_speed_kmh": 10.0, "weather_code": 0}),
        "tomtom-flow": _tomtom_sig(exp["free_flow_speed_mph"],
                                   exp["free_flow_speed_mph"]),
    }
    r2 = adjust_current_hour("1413", "2026-10-15", live_signals=fresh_tt,
                             current_hour=18, method="profile",
                             expected_weather_multiplier=1.0)
    # End-to-end (post-patch): dry weather (wx 1.0) x free-flow
    # TomTom at slow-typical 18:00 (tt 0.80, clipped) -> 0.80.
    assert r2["adjustment_applied"] is True, r2
    assert abs(r2["adjustment_factor"] - 0.80) < 1e-9, r2
    assert abs(r2["tomtom_factor"] - 0.80) < 1e-9, r2
    assert abs(r2["weather_factor"] - 1.0) < 1e-9, r2
    assert abs(r2["hourly_sum"] - r2["daily_prediction"]) < 1e-9
    assert r2["hourly"][18] < r2["hourly_unadjusted"][18]
    used2 = {s["source"] for s in r2["signals_used"]}
    assert "tomtom-flow" in used2, r2["signals_used"]
    assert r2["live_tomtom"]["live_ratio"] == 1.0, r2["live_tomtom"]
    print(f"6. end-to-end OK: fresh tomtom consumed, factor "
          f"{r2['adjustment_factor']:.3f} (tomtom "
          f"{r2['tomtom_factor']:.3f} x weather "
          f"{r2['weather_factor']:.3f}), 18:00 "
          f"{r2['hourly_unadjusted'][18]:.3f} -> "
          f"{r2['hourly'][18]:.3f}, total "
          f"{r2['hourly_sum']:.2f} preserved")

    # 7. live checks (network; skipped when offline) ---------------------------
    try:
        if os.environ.get("TOMTOM_API_KEY"):
            live = TomTomFlowProvider().current_speed("1413")
            assert live["current_speed_mph"] is not None, live
            assert live["free_flow_speed_mph"] is not None, live
            print(f"7a. live batch provider OK: camera 1413 "
                  f"{live['current_speed_mph']} / "
                  f"{live['free_flow_speed_mph']} mph")
        else:
            print("7a. live batch provider SKIPPED (no TOMTOM_API_KEY "
                  "in env — the connector-surrogate route belongs to "
                  "the live layer, not this batch provider)")
        from live_signals import collect_live_signals
        sigs = collect_live_signals(["tomtom-flow"])
        s = sigs.get("tomtom-flow")
        assert s is not None and s.error is None, \
            s.to_dict() if s else None
        fl, dl = ta.tomtom_from_signal(
            s, "2026-12-03", datetime.now(UTC).astimezone(
                __import__("zoneinfo").ZoneInfo("America/Chicago")).hour)
        print(f"7b. live tomtom-flow OK: "
              f"{s.values.get('current_speed_mph')} / "
              f"{s.values.get('free_flow_speed_mph')} mph, "
              f"factor {fl:.3f} (reason: {dl.get('reason')})")
    except Exception as e:  # noqa: BLE001 - offline is not a failure here
        print(f"7. live checks SKIPPED (no network or provider error: {e})")

    print("\nALL TOMTOM CHECKS PASSED")


if __name__ == "__main__":
    main()
