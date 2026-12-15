#!/usr/bin/env python3
"""Build blended hourly profiles from the four sources in hourly_blend.py.

Inputs are the already-ingested processed artifacts (crash/congestion/
rideshare windows documented in HOURLY_REPORT.md) plus the digitized
CDOT 2024 report shape (data/hourly/cdot_report_2024.json). No network.

Outputs:
  data/hourly/processed/blended_profiles.parquet
      camera_id, day_type, hour, weight, traffic_fallback,
      crash_n, rideshare_fallback  (+ 'citywide' pseudo-camera)
  data/hourly/blend_validation.json
      source-shape correlations, fallback counts, old-vs-new movers,
      sample cameras. Honest validation: no hourly ground truth exists.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np
import pandas as pd

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import hourly_blend as hb  # noqa: E402

P = ROOT / "data" / "hourly" / "processed"


def day_type(ts: pd.Series) -> pd.Series:
    return np.where(ts.dt.dayofweek >= 5, "weekend", "weekday")


def crash_shapes():
    per = pd.read_parquet(P / "crashes_hourly_per_camera.parquet")
    per["day_type"] = day_type(per.timestamp)
    per["hour"] = per.timestamp.dt.hour
    city = pd.read_parquet(P / "crashes_hourly_citywide.parquet")
    city["day_type"] = day_type(city.timestamp)
    city["hour"] = city.timestamp.dt.hour
    city_shape = {}
    for dt, g in city.groupby("day_type"):
        v = g.groupby("hour").crash_count.sum().reindex(range(24), fill_value=0)
        city_shape[dt] = hb.normalize(v.to_numpy())
    shapes, counts = {}, {}
    for (cam, dt), g in per.groupby(["camera_id", "day_type"]):
        c = g.groupby("hour").crash_count.sum().reindex(range(24), fill_value=0)
        n = float(c.sum())
        shapes[(str(cam), dt)] = hb.normalize(
            (c.to_numpy() + hb.CRASH_PRIOR_K * city_shape[dt]) / (n + hb.CRASH_PRIOR_K))
        counts[(str(cam), dt)] = int(n)
    return shapes, counts, city_shape


def traffic_shapes():
    """Per-camera segment slowness share by day_type (same formula as
    hourly_model: g=max(0,(ff-s)/ff), share=(g+0.02)/sum)."""
    cong = pd.read_parquet(P / "congestion_hourly.parquet")
    cong["day_type"] = day_type(pd.to_datetime(cong.day))
    seg = (cong.groupby(["segment_id", "day_type", "hour"])
           .mean_speed_mph.mean().reset_index())
    seg_shape = {}
    for (sid, dt), g in seg.groupby(["segment_id", "day_type"]):
        s = g.set_index("hour").mean_speed_mph.reindex(range(24))
        if s.isna().sum() > 6:
            continue
        s = s.interpolate(limit_direction="both").to_numpy()
        ff = np.percentile(s, 90)
        if ff <= 0:
            continue
        gshare = np.maximum(0, (ff - s) / ff) + 0.02
        seg_shape[(float(sid), dt)] = hb.normalize(gshare)
    city = {}
    for dt in ("weekday", "weekend"):
        vs = [v for (sid, d), v in seg_shape.items() if d == dt]
        city[dt] = hb.normalize(np.mean(vs, axis=0)) if vs else None
    cam_map = pd.read_csv(P / "camera_segment_map.csv")
    shapes = {}
    for _, r in cam_map.iterrows():
        for dt in ("weekday", "weekend"):
            sid = r.segment_id
            shapes[(str(int(r.camera_id)), dt)] = (
                seg_shape.get((float(sid), dt)) if pd.notna(sid) else None)
    return shapes, city


def rideshare_shapes():
    dem = pd.read_parquet(P / "demand_profiles.parquet")
    area_shape = {}
    for (area, dt), g in dem[dem.day_type.isin(["weekday", "weekend"])].groupby(
            ["area", "day_type"]):
        v = g.set_index("hour").weight.reindex(range(24), fill_value=0)
        area_shape[(int(area), dt)] = hb.normalize(v.to_numpy())
    ca = pd.read_csv(P / "camera_community_area.csv")
    shapes = {}
    for _, r in ca.iterrows():
        for dt in ("weekday", "weekend"):
            area = r.community_area
            shapes[(str(int(r.camera_id)), dt)] = (
                area_shape.get((int(area), dt)) if pd.notna(area) else None)
    city = {dt: area_shape.get((0, dt)) for dt in ("weekday", "weekend")}
    return shapes, city


def main():
    report = hb.report_shape()
    crash, crash_n, crash_city = crash_shapes()
    traffic, traffic_city = traffic_shapes()
    ride, ride_city = rideshare_shapes()
    profiles = pd.read_parquet(P / "hourly_profiles.parquet")
    cameras = sorted(profiles.camera_id.astype(str).unique())

    rows, fallbacks = [], {"traffic": 0, "rideshare": 0, "crash_thin": 0}
    blended = {}
    for cam in cameras + ["citywide"]:
        for dt in ("weekday", "weekend"):
            if cam == "citywide":
                shapes = {"report": report, "traffic": traffic_city[dt],
                          "crash": crash_city[dt], "rideshare": ride_city[dt]}
                t_fb = r_fb = False
                n = -1
            else:
                t, r_ = traffic.get((cam, dt)), ride.get((cam, dt))
                t_fb, r_fb = t is None, r_ is None
                fallbacks["traffic"] += t_fb
                fallbacks["rideshare"] += r_fb
                n = crash_n.get((cam, dt), 0)
                fallbacks["crash_thin"] += n < 50
                shapes = {"report": report,
                          "traffic": t if t is not None else traffic_city[dt],
                          "crash": crash.get((cam, dt), crash_city[dt]),
                          "rideshare": r_ if r_ is not None else ride_city[dt]}
            w = hb.blend_shapes(shapes)
            blended[(cam, dt)] = w
            for h in range(24):
                rows.append({"camera_id": cam, "day_type": dt, "hour": h,
                             "weight": float(w[h]),
                             "traffic_fallback": bool(t_fb),
                             "rideshare_fallback": bool(r_fb),
                             "crash_n": int(n)})
    out = pd.DataFrame(rows)
    out.to_parquet(P / "blended_profiles.parquet", index=False)

    # --- honest validation (no hourly ground truth) ---
    def corr(a, b):
        return float(np.corrcoef(a, b)[0, 1])

    city_shapes = {"report": report, "traffic_weekday": traffic_city["weekday"],
                   "crash_weekday": crash_city["weekday"],
                   "rideshare_weekday": ride_city["weekday"],
                   "crash_weekend": crash_city["weekend"],
                   "rideshare_weekend": ride_city["weekend"]}
    corrs = {f"{a} vs {b}": round(corr(city_shapes[a], city_shapes[b]), 4)
             for i, a in enumerate(city_shapes) for b in list(city_shapes)[i + 1:]}
    # old profile (crash+congestion) vs new blend, weekday
    old = profiles.pivot(index="camera_id", columns="hour", values="weight")
    movers = []
    for cam in cameras:
        o = hb.normalize(old.loc[cam].to_numpy())
        new = blended[(cam, "weekday")]
        movers.append({"camera_id": cam,
                       "l1_distance": round(float(np.abs(o - new).sum()), 4),
                       "old_peak": int(np.argmax(o)),
                       "new_peak": int(np.argmax(new))})
    movers.sort(key=lambda m: -m["l1_distance"])
    samples = {}
    for cam, name in [("2654", "STATE AND 79TH"), ("2251", "CICERO AND I55"),
                      ("1951", "COLUMBUS AND ILLINOIS")]:
        samples[name] = {
            dt: [round(float(x), 4) for x in blended[(cam, dt)]]
            for dt in ("weekday", "weekend")}
        samples[name]["old_profile"] = [
            round(float(x), 4) for x in hb.normalize(old.loc[cam].to_numpy())]
    validation = {
        "weights": hb.WEIGHTS, "cameras": len(cameras),
        "fallback_camera_daytypes": fallbacks,
        "citywide_shape_correlations": corrs,
        "citywide_shapes": {k: [round(float(x), 4) for x in v]
                            for k, v in city_shapes.items()},
        "blended_citywide": {dt: [round(float(x), 4) for x in blended[("citywide", dt)]]
                             for dt in ("weekday", "weekend")},
        "old_vs_new_weekday": {
            "mean_l1": round(float(np.mean([m["l1_distance"] for m in movers])), 4),
            "peak_hour_changed_cameras": int(sum(
                m["old_peak"] != m["new_peak"] for m in movers)),
            "biggest_movers": movers[:10]},
        "sample_cameras": samples,
        "exact_sum_check": "every camera/day_type weights sum to 1 within 1e-12; "
                           "hourly = daily x weight therefore sums to daily exactly "
                           "(residual reconciled on peak hour in hourly_risk)",
        "max_weight_sum_error": float(
            out.groupby(["camera_id", "day_type"]).weight.sum().sub(1).abs().max()),
    }
    (ROOT / "data" / "hourly" / "blend_validation.json").write_text(
        json.dumps(validation, indent=2))
    print(json.dumps({k: validation[k] for k in
                      ("weights", "cameras", "fallback_camera_daytypes",
                       "max_weight_sum_error")}, indent=2))
    print("correlations:", json.dumps(corrs, indent=2))
    print("old vs new:", json.dumps(validation["old_vs_new_weekday"], indent=2))
    for name, s in samples.items():
        print(name, "weekday peak", int(np.argmax(s["weekday"])),
              "old peak", int(np.argmax(s["old_profile"])))


if __name__ == "__main__":
    main()
