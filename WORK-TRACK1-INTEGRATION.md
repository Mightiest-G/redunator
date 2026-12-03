# WORK-TRACK1-INTEGRATION.md — TomTom wiring into `live_adjust.py`

**Track 1 (TomTom) — for the coordinator to apply after merging.**
`live_adjust.py` is shared with the events track, so this file — not a
direct edit — carries the exact patch. All old-text blocks below were
copied verbatim from `live_adjust.py` as it stands at
2026-12-03 ~02:00 CST; if the events track has already changed the
same regions, re-base by hand instead of applying blindly.

**What this patch does:** consumes the fresh `tomtom-flow` signal in
`adjust_current_hour` as a second delta factor (weather × TomTom,
product clipped to the existing [0.80, 1.25] bound), on the profile
path only. The factor itself lives in the new module
`tomtom_adjust.py` — see its docstring for the full decision record
(delta-vs-direct, ratio normalisation, model-path refusal).

**What it does NOT do:** it does not change what the API serves.
`backend/routers/live.py::_build_response` hard-codes
`adjustment_applied: False, adjustment_factor: 1.0` and always serves
`adj["hourly_unadjusted"]` — the live adjustment does not ship, by
design (the weather backtest verdict is that it does not beat its
baseline). After this patch, `adjust_current_hour` computes and
audits the TomTom factor, but serving adjusted values is a separate,
explicit product decision — see "NOT included: router" at the end.
One visible side effect on the API response even without that
decision: `_build_response` re-partitions signals at serve time, so
a fresh `tomtom-flow` will now appear under `signals_used` in the
`live_adjustment` audit block (accurate — its values entered the
adjustment computation) while the served `adjustment_factor` stays
hard-coded 1.0.

**Verification after applying:** run
`~/workspace/redunator-venv/bin/python test_tomtom_adjust.py`
(after applying the check-6 update in "Test update" below),
`smoke_test_live_adjust.py`, and `smoke_test_live_signals.py`.
Pre-patch, `test_tomtom_adjust.py` passes 7/7 and both smoke tests
pass. Post-patch expectations: `smoke_test_live_adjust.py` checks
1–7 still pass unchanged (no `tomtom-flow` in their fabricated
dicts, or it is errored/stale, so the TomTom factor is 1.0);
`validate_live_adjust.py` is unaffected (it imports only
`apply_hour_adjustment` / `weather_delta_factor`).

---

## Edit 1 — import `tomtom_from_signal`

**File:** `live_adjust.py`, after the `live_signals` import block.

Old:
```python
from live_signals import (
    CHICAGO_TZ,
    UTC,
    LiveSignal,
    collect_live_signals,
    is_stale,
)
```

New:
```python
from live_signals import (
    CHICAGO_TZ,
    UTC,
    LiveSignal,
    collect_live_signals,
    is_stale,
)
from tomtom_adjust import tomtom_from_signal
```

(No import cycle: `tomtom_adjust` imports `hourly_model` and
`live_signals` only, never `live_adjust`.)

---

## Edit 2 — model-path reason constant for TomTom

**File:** `live_adjust.py`, immediately after `MODEL_PATH_REASON`.

Old:
```python
MODEL_PATH_REASON = (
    "base method is the Poisson model, which already ingests "
    "precipitation/snowfall/temperature/wind as features; there is "
    "no separable 'expected' weather multiplier to take a delta "
    "against, and layering the assumed weather multiplier on top "
    "would double-count the same weather (backtest variant LIVE-B: "
    "it loses). Adjustment not applied."
)
```

New:
```python
MODEL_PATH_REASON = (
    "base method is the Poisson model, which already ingests "
    "precipitation/snowfall/temperature/wind as features; there is "
    "no separable 'expected' weather multiplier to take a delta "
    "against, and layering the assumed weather multiplier on top "
    "would double-count the same weather (backtest variant LIVE-B: "
    "it loses). Adjustment not applied."
)

TOMTOM_MODEL_PATH_REASON = (
    "base method is the Poisson model, which already takes "
    "speed_ratio as a learned feature; there is no separable "
    "'expected' traffic multiplier to take a delta against, and "
    "layering the TomTom delta on top would double-count the "
    "model's own speed response. Adjustment not applied."
)
```

---

## Edit 3 — module docstring: TomTom section

**File:** `live_adjust.py`, module docstring. Insert the TomTom
section between the Divvy paragraph and the `Staleness` header.

Old:
```python
with the reason, never under ``signals_used``.

Staleness
---------
```

New:
```python
with the reason, never under ``signals_used``.

TomTom (Track 1)
----------------
`tomtom-flow` IS consumed, as a second delta factor on the current
hour — see `tomtom_adjust.py` for the decision record. The baseline
already embeds the TYPICAL slowness shape for the hour (profile
path: `hourly_model.slowness_multipliers_for_day`; the congestion
term is all 1.0 after 2026-04-30 because that feed is dead), so the
live factor must be a delta against typical, exactly like weather:
`factor = 1 + (r_typ - r_live) / r_typ` where `r_live` is the live
Loop segment speed as a fraction of its free-flow speed and `r_typ`
is the Loop's typical ratio for the hour from the trip-speed
profiles. A perfectly typical hour gives exactly 1.0 (no
double-count). Each side is normalised by its own free-flow speed:
comparing absolute speeds is wrong here — verified live 2026-12-03
~02:00 CST, the TomTom Loop point reads 10.56 mph at free flow
while the Loop trip-profile mean for that hour is 30.2 mph, so an
absolute-speed comparison would pin the factor at its 1.25 maximum
on a free-flowing 2 am hour. The factor is clipped to [0.80, 1.25]
(`hourly_model`'s congestion clip, the same range as the weather
clip) and multiplied with the weather factor; the product is clipped
to the same [0.80, 1.25] bound, so the total move on the current
hour never exceeds the bound the weather-only adjustment already
documented. On the model path the TomTom factor is refused, like
weather (the model takes `speed_ratio` as a learned feature).
A missing, stale, errored, closed-road, or low-confidence
tomtom-flow signal leaves the TomTom factor at 1.0 and is listed in
`signals_dropped_stale` — never a crash, never an invented value.
Honest limit: the live signal is ONE Loop point, a citywide proxy —
it cannot see a jam on the camera's own street. Per-camera live
speeds are the batch job (`traffic_flow.TomTomFlowProvider`), not
this layer.

Staleness
---------
```

---

## Edit 4 — `_partition_signals`: consume fresh `tomtom-flow`

**File:** `live_adjust.py`, `_partition_signals`.

### 4a — docstring

Old:
```python
    """Split collected signals into used / dropped-stale / ignored.

    "Used" here means the weather providers whose values the
    adjustment can consume (open-meteo-current, open-meteo-forecast);
    freshness is re-checked at ``now`` with `is_stale`. Divvy is
    fresh-or-not but never consumed (see module docstring) and is
    reported under "ignored". Key-ready providers without keys
    surface as error results and land in "dropped" with their
    error as the reason.
    Returns (used, dropped, ignored), each a list of dicts with
    source + fetched_at (+ as_of / reason).
    """
```

New:
```python
    """Split collected signals into used / dropped-stale / ignored.

    "Used" here means the providers whose values the adjustment can
    consume (open-meteo-current, open-meteo-forecast, tomtom-flow);
    freshness is re-checked at ``now`` with `is_stale`. Divvy is
    fresh-or-not but never consumed (see module docstring) and is
    reported under "ignored". Key-ready providers without keys
    surface as error results and land in "dropped" with their
    error as the reason.
    Returns (used, dropped, ignored), each a list of dicts with
    source + fetched_at (+ as_of / reason).
    """
```

### 4b — branch (insert before the final `else`)

Old:
```python
        elif name in ("open-meteo-current", "open-meteo-forecast"):
            if stale_now:
                entry["reason"] = (sig.error or
                                   f"stale: older than max age "
                                   f"{sig.max_age_seconds}s")
                dropped.append(entry)
            else:
                used.append(entry)
        else:
            # Key-ready providers (tomtom-flow, here-flow, cta-bus)
            # and anything unknown: not consumed by this adjustment.
```

New:
```python
        elif name in ("open-meteo-current", "open-meteo-forecast"):
            if stale_now:
                entry["reason"] = (sig.error or
                                   f"stale: older than max age "
                                   f"{sig.max_age_seconds}s")
                dropped.append(entry)
            else:
                used.append(entry)
        elif name == "tomtom-flow":
            if stale_now:
                entry["reason"] = (sig.error or
                                   f"stale: older than max age "
                                   f"{sig.max_age_seconds}s")
                dropped.append(entry)
            else:
                used.append(entry)
        else:
            # Key-ready providers (here-flow, cta-bus) and anything
            # unknown: not consumed by this adjustment.
```

---

## Edit 5 — `adjust_current_hour`: combine weather × TomTom

**File:** `live_adjust.py`, `adjust_current_hour`.

### 5a — docstring first line

Old:
```python
    """Adjust the current hour of one camera-day with live weather.
```

New:
```python
    """Adjust the current hour of one camera-day with live weather
    and live TomTom traffic (see `tomtom_adjust.py`).
```

### 5b — factor computation block

Old:
```python
    notes: list[str] = []
    adjustment_applied = False
    factor = 1.0
    live_wx = {"precipitation_mm": None, "snowfall_cm": None,
               "wind_speed_kmh": None, "precip_source": None}
    expected_mult = 1.0
    expected_prov = "not evaluated"

    is_model_path = str(base["method"]).startswith("model")
    if is_model_path:
        notes.append(MODEL_PATH_REASON)
        expected_prov = ("model path: no separable expected multiplier")
    else:
        if expected_weather_multiplier is not None:
            expected_mult = float(expected_weather_multiplier)
            expected_prov = "caller-supplied override"
        else:
            expected_mult, expected_prov = _expected_weather_multiplier(
                str(camera_id), date_ts, current_hour)
        live_wx = _live_weather_for_hour(live_signals, lookup_hour)
        if live_wx["precipitation_mm"] is None \
                and live_wx["wind_speed_kmh"] is None:
            notes.append(
                "no fresh live weather value for the current hour "
                "(both Open-Meteo signals stale, errored, or missing "
                "the hour) — adjustment degrades to the unadjusted "
                "baseline.")
        else:
            factor = weather_delta_factor(
                live_wx["precipitation_mm"], live_wx["snowfall_cm"],
                live_wx["wind_speed_kmh"], expected_mult)
            if factor == 1.0:
                notes.append(
                    "live weather multiplier equals the expected "
                    "multiplier for this hour (factor 1.0) — no new "
                    "information; baseline unchanged.")
            else:
                adjustment_applied = True
```

New:
```python
    notes: list[str] = []
    adjustment_applied = False
    factor = 1.0
    wx_factor = 1.0
    tt_factor = 1.0
    live_wx = {"precipitation_mm": None, "snowfall_cm": None,
               "wind_speed_kmh": None, "precip_source": None}
    expected_mult = 1.0
    expected_prov = "not evaluated"
    live_tt: dict = {}

    is_model_path = str(base["method"]).startswith("model")
    if is_model_path:
        notes.append(MODEL_PATH_REASON)
        notes.append(TOMTOM_MODEL_PATH_REASON)
        expected_prov = ("model path: no separable expected multiplier")
    else:
        if expected_weather_multiplier is not None:
            expected_mult = float(expected_weather_multiplier)
            expected_prov = "caller-supplied override"
        else:
            expected_mult, expected_prov = _expected_weather_multiplier(
                str(camera_id), date_ts, current_hour)
        live_wx = _live_weather_for_hour(live_signals, lookup_hour)
        if live_wx["precipitation_mm"] is None \
                and live_wx["wind_speed_kmh"] is None:
            notes.append(
                "no fresh live weather value for the current hour "
                "(both Open-Meteo signals stale, errored, or missing "
                "the hour) — no weather delta for this hour.")
        else:
            wx_factor = weather_delta_factor(
                live_wx["precipitation_mm"], live_wx["snowfall_cm"],
                live_wx["wind_speed_kmh"], expected_mult)
            if wx_factor == 1.0:
                notes.append(
                    "live weather multiplier equals the expected "
                    "multiplier for this hour (factor 1.0) — no new "
                    "information; baseline unchanged.")
        # TomTom (Track 1): delta against the Loop's typical speed
        # ratio for the hour — see tomtom_adjust.py. Profile path
        # only (the model path returns above); a missing, stale, or
        # errored tomtom-flow signal leaves tt_factor 1.0.
        tt_factor, live_tt = tomtom_from_signal(
            live_signals.get("tomtom-flow"), date_ts, current_hour,
            now=now)
        if ("tomtom-flow" in live_signals and tt_factor == 1.0
                and live_tt.get("reason")):
            notes.append(
                "tomtom-flow not consumed for the current hour: "
                f"{live_tt['reason']}")
        # The two deltas multiply (independent signals); the product
        # is clipped to the same [FACTOR_MIN, FACTOR_MAX] bound the
        # weather-only adjustment already documented, so the total
        # move on the current hour never exceeds it.
        factor = float(min(max(wx_factor * tt_factor,
                               FACTOR_MIN), FACTOR_MAX))
        if factor != 1.0:
            adjustment_applied = True
```

Notes on this hunk (for the reviewer, not the patch):
- The weather-missing note drops "— adjustment degrades to the
  unadjusted baseline." because the TomTom delta may still apply;
  it now says only that there is no weather delta.
- `wx_factor` / `tt_factor` default to 1.0, so every existing call
  with no `tomtom-flow` signal behaves exactly as before (product
  with 1.0). `smoke_test_live_adjust.py` checks 3, 4, 6 assert
  exact factors and still hold.
- `live_tt` is `{}` on the model path (no TomTom lookup there).

### 5c — return dict: report both factors

Old:
```python
        "adjustment_applied": bool(adjustment_applied),
        "adjustment_factor": float(factor),
        "live_weather_multiplier": float(live_mult),
```

New:
```python
        "adjustment_applied": bool(adjustment_applied),
        "adjustment_factor": float(factor),
        "weather_factor": float(wx_factor),
        "tomtom_factor": float(tt_factor),
        "live_tomtom": live_tt,
        "live_weather_multiplier": float(live_mult),
```

---

## Edit 6 — `LIVE_CONTRACT.md`: document the new fields (docs only)

**File:** `LIVE_CONTRACT.md`, the `live_adjustment` field table.

Old:
```python
| `adjustment_applied` | bool | Whether the current hour was changed. `false` until the adjustment ships, and `false` whenever no fresh weather signal exists or the live multiplier equals the expected one. |
| `adjustment_factor` | float | `live_weather_multiplier / expected_weather_multiplier`, clipped to [0.8, 1.25]. 1.0 when not applied. |
```

New:
```python
| `adjustment_applied` | bool | Whether the current hour was changed. `false` until the adjustment ships, and `false` whenever no fresh weather/TomTom signal exists or both live deltas equal their expected values. |
| `adjustment_factor` | float | `weather_factor * tomtom_factor`, clipped to [0.8, 1.25]. 1.0 when not applied. |
| `weather_factor` | float | `live_weather_multiplier / expected_weather_multiplier`, clipped to [0.8, 1.25]. 1.0 when no fresh weather signal. |
| `tomtom_factor` | float | Live TomTom delta, `1 + (r_typ - r_live) / r_typ` (see `tomtom_adjust.py`), clipped to [0.8, 1.25]. 1.0 when no fresh tomtom-flow signal, or on the model path. |
| `live_tomtom` | object | TomTom audit detail: live current/free-flow speeds (mph), live and expected speed ratios, Loop typical/free-flow profile speeds, `confidence`, `road_closure`, and `reason` when not consumed. `{}` on the model path. |
```

And in the same table, the `signals_used` row — append "tomtom-flow
is now a consumed source when fresh; Divvy and the other key-ready
providers remain ignored/dropped as before." (Wording at the
coordinator's discretion; the table rows above are the load-bearing
part.)

---

## Test update — `test_tomtom_adjust.py` check 6 (post-patch only)

Check 6 currently asserts the PRE-patch behaviour (fresh
`tomtom-flow` ignored by `adjust_current_hour`). After applying
Edits 1–5 it becomes a true end-to-end test; replace its first
half as follows. Do NOT apply this before Edits 1–5, or the check
fails.

Old (in `test_tomtom_adjust.py`, check 6):
```python
    r2 = adjust_current_hour("1413", "2026-10-15", live_signals=fresh_tt,
                             current_hour=18, method="profile",
                             expected_weather_multiplier=1.0)
    assert r2["adjustment_factor"] == 1.0, r2["adjustment_factor"]
    assert r2["adjustment_applied"] is False
    ignored = {s["source"] for s in r2["signals_ignored"]}
    assert "tomtom-flow" in ignored, r2["signals_ignored"]
    # The same signal through this module: factor for 18:00 on
    # 2026-10-15 (Thu, weekday). Loop typical ratio at 18:00:
    exp18 = ta.expected_speed_ratio("2026-10-15", 18)
    f11, _ = ta.tomtom_from_signal(fresh_tt["tomtom-flow"],
                                   "2026-10-15", 18, now=NOW)
    assert f11 != 1.0, (f11, exp18)  # free-flow live vs slow typical 18:00
    raw11 = 1 + (exp18["ratio"] - 1.0) / exp18["ratio"]
    assert abs(f11 - min(max(raw11, ta.TOMTOM_FACTOR_MIN),
                         ta.TOMTOM_FACTOR_MAX)) < 1e-9, (f11, raw11)
    composed = apply_hour_adjustment(r2["hourly_unadjusted"], 18, f11)
    assert abs(sum(composed) - r2["daily_prediction"]) < 1e-9
    assert composed[18] != r2["hourly_unadjusted"][18]
    print(f"6. seam OK: pre-patch adjust ignores fresh tomtom "
          f"(factor 1.0, ignored); module factor for 18:00 = "
          f"{f11:.3f}; composed application preserves daily total "
          f"{r2['daily_prediction']:.2f}")
```

New:
```python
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
```

(With the replacement, `apply_hour_adjustment` is still imported
and used by the module — no import cleanup needed. The `exp18` /
`f11` composition lines are deleted by the replacement.)

---

## NOT included: router (decision needed, not a patch)

`backend/routers/live.py::_build_response` deliberately serves the
UNADJUSTED baseline (`adj["hourly_unadjusted"]`,
`adjustment_applied: False`, `adjustment_factor: 1.0`) with the
comment "the live adjustment does not ship". This track does not
change that: serving TomTom-adjusted (or weather-adjusted) values
is a product decision for Gabriel/the coordinator, and the weather
backtest verdict (REALTIME_REPORT.md §4) is that the adjustment
does not beat its baseline. If that decision ever flips to "ship",
the router change is: use `adj["hourly"]` instead of
`adj["hourly_unadjusted"]`, pass through `adj["adjustment_applied"]`
/ `adj["adjustment_factor"]`, and add `tomtom_factor` /
`live_tomtom` to the `live_adjustment` audit block — plus a
TomTom reason line. Do not apply any of that as part of this track.

---

## Files in this track (for the merge)

| File | Change |
|---|---|
| `tomtom_adjust.py` | NEW — delta-factor module (this track's core) |
| `traffic_flow.py` | `TomTomFlowProvider` implemented for real (batch side); `_ApiKeyProvider` + module docstrings updated; HERE still a placeholder |
| `test_tomtom_adjust.py` | NEW — 7 checks, all passing pre-patch (see "Test update" above for the post-patch check-6 swap) |
| `WORK-TRACK1-INTEGRATION.md` | THIS FILE — exact patch for `live_adjust.py` + `LIVE_CONTRACT.md` doc update |
| `live_signals.py` | UNCHANGED — its `TomTomFlowProvider` was already a real client (verified live); no edit needed |
| `live_adjust.py` | UNCHANGED by this track — see patch above |
| `backend/routers/live.py` | UNCHANGED — see "NOT included" above |
