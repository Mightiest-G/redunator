#!/usr/bin/env python3
"""Redunator — retrain v3 (school-calendar features).

Trains the daily model on the SAME split the live v2 was validated on
(rolling 90-day holdout from the latest data: train <= 2026-08-19,
test 2026-08-20 -> 2026-11-17) and compares against v2 RE-SCORED on
that same test set, same metrics (RMSE / MAE, predictions clipped
at 0). Same RF + XGBoost hyper-parameters as train.py / train_v2.py.

Variants (all on data/processed/red_light_features.parquet):
  base17       : the 17 v1 features (the live v2 feature set)
  school_day   : base17 + is_school_day  (== train.py FEATURES now)
  school_both  : base17 + is_school_day + school_break

school_break is a 7-code categorical-as-int (0 in session, 1 summer,
2 winter, 3 spring, 4 Thanksgiving, 5 single day, 6 weekend); it
subsumes is_school_day and overlaps is_weekend/dow, so it ships only
if it beats school_day alone on BOTH metrics. See the metrics JSON
for the numbers.

Ship rule (same as retrain_monthly.decide_promotion, enforced here):
  PROMOTE iff the RF model of the best school variant beats the
  re-scored v2 on BOTH RMSE and MAE (strict — a tie refuses) AND
  beats the naive baseline (cam_mean_pre_test) on RMSE AND beats the
  same-retrain base17 (no school features) on BOTH metrics. The
  base17 leg is the control that isolates the feature: without it a
  rebuild artifact can pass as a feature win (that is exactly what
  happened on 2026-12-03 — school_both beat v2 by 0.0015/0.0003 while
  base17 beat school_both on both metrics, so the promotion was
  rolled back and the gate gained this leg).
  Promotion writes versioned redunator_brain_v3.joblib/.json/.onnx
  and moves live_model.json to v3. v1/v2 files are NEVER overwritten.
  If nothing wins, no model file is written and v2 stays live.

Usage:
    python train_v3.py [--skip-rf] [--skip-xgb] [--only VARIANT]
"""

from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

import joblib
import numpy as np
import pandas as pd

BASE = Path(__file__).resolve().parent
FEATURES_PATH = BASE / "data" / "processed" / "red_light_features.parquet"
METRICS_PATH = BASE / "data" / "processed" / "model_metrics_v3.json"
V2_MODEL_PATH = BASE / "redunator_brain_v2.joblib"
V3_MODEL_PATH = BASE / "redunator_brain_v3.joblib"
V3_ONNX_PATH = BASE / "redunator_brain_v3.onnx"
V3_SIDECAR_PATH = BASE / "redunator_brain_v3.json"
LIVE_POINTER = BASE / "live_model.json"

# Same split as the live v2's monthly-retrain validation: rolling
# 90-day holdout, latest data 2026-11-17 -> train_end 2026-08-19.
TRAIN_END = "2026-08-19"
TEST_START = "2026-08-20"

BASE17 = [
    "dow", "month", "year", "season", "day_of_year",
    "is_weekend", "is_holiday",
    "days_since_first",
    "lag_1d", "roll_mean_7d", "roll_mean_30d",
    "cam_mean_pre_test", "cam_std_pre_test", "cam_n_days_pre_test",
    "latitude", "longitude",
    "cam_code",
]
TARGET = "violations"

VARIANTS = {
    "base17": BASE17,
    "school_day": BASE17 + ["is_school_day"],
    "school_both": BASE17 + ["is_school_day", "school_break"],
}


def load_and_split():
    df = pd.read_parquet(FEATURES_PATH)
    df["date"] = pd.to_datetime(df["date"])
    train_mask = df["date"] <= TRAIN_END
    train_cams = sorted(df.loc[train_mask, "camera_id"].unique())
    new_cams = sorted(set(df["camera_id"]) - set(train_cams))
    if new_cams:
        print(f"WARNING: dropping {len(new_cams)} camera(s) with no "
              f"train history from this run: {new_cams}")
        df = df[~df["camera_id"].isin(new_cams)].copy()
        train_mask = df["date"] <= TRAIN_END
    code_map = {c: i for i, c in enumerate(train_cams)}
    df["cam_code"] = df["camera_id"].map(code_map).astype("int32")
    for col in ("lag_1d", "roll_mean_7d", "roll_mean_30d"):
        df[col] = df[col].fillna(0)
    med_lat = df.loc[train_mask, "latitude"].median()
    med_lon = df.loc[train_mask, "longitude"].median()
    df["latitude"] = df["latitude"].fillna(med_lat)
    df["longitude"] = df["longitude"].fillna(med_lon)
    train = df[train_mask]
    test = df[df["date"] >= TEST_START]
    assert set(test["camera_id"]) <= set(train["camera_id"])
    return train, test, med_lat, med_lon


def metrics(y_true, y_pred):
    y_true = np.asarray(y_true, dtype=float)
    y_pred = np.asarray(y_pred, dtype=float)
    err = y_pred - y_true
    return {"rmse": float(np.sqrt(np.mean(err ** 2))),
            "mae": float(np.mean(np.abs(err)))}


def fit_rf(X_train, y_train):
    from sklearn.ensemble import RandomForestRegressor
    rf = RandomForestRegressor(
        n_estimators=150, max_features=0.5, min_samples_leaf=5,
        max_depth=12, n_jobs=3, random_state=42)
    rf.fit(X_train, y_train)
    return rf


def fit_xgb(X_train, y_train):
    import xgboost as xgb
    xg = xgb.XGBRegressor(
        n_estimators=600, max_depth=8, learning_rate=0.05,
        subsample=0.8, colsample_bytree=0.8, tree_method="hist",
        n_jobs=3, random_state=42)
    xg.fit(X_train, y_train)
    return xg


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--skip-rf", action="store_true")
    ap.add_argument("--skip-xgb", action="store_true")
    ap.add_argument("--only", default=None, choices=list(VARIANTS),
                    help="run a single variant (checkpointed; resume-safe)")
    args = ap.parse_args()

    t0 = time.time()
    train, test, med_lat, med_lon = load_and_split()
    test_end = str(test["date"].max().date())
    y_train = train[TARGET].to_numpy(dtype=np.float32)
    y_test = test[TARGET].to_numpy(dtype=np.float32)
    print(f"train rows: {len(train):,}  test rows: {len(test):,}  "
          f"test {TEST_START} -> {test_end}", flush=True)
    print(f"test target mean: {y_test.mean():.3f}", flush=True)

    if METRICS_PATH.exists():
        results = json.loads(METRICS_PATH.read_text())
        print(f"resuming from existing {METRICS_PATH} "
              f"(variants done: {sorted(results.get('variants', {}))})",
              flush=True)
    else:
        results = {
            "split": {"train_end": TRAIN_END, "test_start": TEST_START,
                      "test_end": test_end,
                      "note": "same split as the live v2 monthly-retrain "
                              "validation (rolling 90-day holdout)"},
            "target": TARGET,
            "variants": {},
        }
    fitted: dict = {}

    # --- Naive baseline + v2 re-scored on THIS test set -----------------
    if "naive_baseline" not in results:
        results["naive_baseline"] = metrics(
            y_test, test["cam_mean_pre_test"].to_numpy(dtype=np.float32))
        print(f"naive baseline  RMSE {results['naive_baseline']['rmse']:.4f}  "
              f"MAE {results['naive_baseline']['mae']:.4f}", flush=True)
    if "v2_rescored" not in results:
        v2 = joblib.load(V2_MODEL_PATH)
        v2_pred = np.clip(
            v2.predict(test[BASE17].to_numpy(dtype=np.float32)), 0, None)
        results["v2_rescored"] = metrics(y_test, v2_pred)
        results["v2_rescored"]["test_rows"] = int(len(test))
        print(f"v2 re-scored    RMSE {results['v2_rescored']['rmse']:.4f}  "
              f"MAE {results['v2_rescored']['mae']:.4f}  "
              f"(recorded: 3.2908 / 2.1178)", flush=True)
    METRICS_PATH.write_text(json.dumps(results, indent=2))

    variants = VARIANTS if not args.only else {args.only: VARIANTS[args.only]}
    for name, feats in variants.items():
        done = results["variants"].get(name, {})
        if (not args.skip_rf and "random_forest" in done
                and (args.skip_xgb or "xgboost" in done)):
            print(f"{name:11s} already in {METRICS_PATH} — skipping",
                  flush=True)
            continue
        X_train = train[feats].to_numpy(dtype=np.float32)
        X_test = test[feats].to_numpy(dtype=np.float32)
        row: dict = done if isinstance(done, dict) else {}
        row["features"] = feats
        if not args.skip_rf and "random_forest" not in row:
            t = time.time()
            rf = fit_rf(X_train, y_train)
            row["random_forest"] = metrics(
                y_test, np.clip(rf.predict(X_test), 0, None))
            fitted[(name, "random_forest")] = rf
            print(f"{name:11s} RF   RMSE {row['random_forest']['rmse']:.4f}  "
                  f"MAE {row['random_forest']['mae']:.4f}  "
                  f"({time.time() - t:.0f}s)", flush=True)
        if not args.skip_xgb and "xgboost" not in row:
            t = time.time()
            xg = fit_xgb(X_train, y_train)
            row["xgboost"] = metrics(
                y_test, np.clip(xg.predict(X_test), 0, None))
            fitted[(name, "xgboost")] = xg
            print(f"{name:11s} XGB  RMSE {row['xgboost']['rmse']:.4f}  "
                  f"MAE {row['xgboost']['mae']:.4f}  "
                  f"({time.time() - t:.0f}s)", flush=True)
        results["variants"][name] = row
        results["complete"] = False
        METRICS_PATH.write_text(json.dumps(results, indent=2))
        print(f"checkpointed {name} -> {METRICS_PATH}", flush=True)

    if args.only:
        print("single-variant run done (no ship decision); "
              "run without --only to finalise.", flush=True)
        print(f"total elapsed: {time.time() - t0:.0f}s", flush=True)
        return

    # --- Ship decision ---------------------------------------------------
    # RF is the shipped model kind (v1's and v2's winner). A school
    # variant ships only if its RF beats the re-scored v2 on BOTH
    # metrics AND beats the naive baseline on RMSE AND beats the
    # same-retrain base17 on BOTH metrics (the control: a win that
    # base17 also achieves is a rebuild artifact, not a feature win).
    # school_both is preferred only if it beats school_day on both
    # metrics; otherwise the simpler school_day wins.
    v2m = results["v2_rescored"]
    naive = results["naive_baseline"]
    base = results["variants"].get("base17", {}).get("random_forest")
    ship = None
    order = ["school_both", "school_day"]
    for name in order:
        rf = results["variants"].get(name, {}).get("random_forest")
        if not rf:
            continue
        beats_base = True
        if base:
            beats_base = (rf["rmse"] < base["rmse"]
                          and rf["mae"] < base["mae"])
        if (rf["rmse"] < v2m["rmse"] and rf["mae"] < v2m["mae"]
                and rf["rmse"] < naive["rmse"] and beats_base):
            # school_both must ALSO beat school_day on both metrics to
            # justify the extra feature; otherwise fall through to the
            # simpler variant.
            if name == "school_both":
                sd = results["variants"].get("school_day", {}).get(
                    "random_forest")
                if sd and not (rf["rmse"] < sd["rmse"]
                               and rf["mae"] < sd["mae"]):
                    continue
            ship = (name, "random_forest")
            break
    results["ship_decision"] = {
        "shipped": ship is not None,
        "variant": ship[0] if ship else None,
        "model": ship[1] if ship else None,
        "v2_rescored": v2m,
        "rule": "RF school variant must beat re-scored v2 (same holdout, "
                "same metrics) on BOTH RMSE and MAE (strict) AND beat the "
                "naive baseline on RMSE AND beat the same-retrain base17 "
                "(no school features) on BOTH metrics — the base17 leg "
                "is the control that isolates the feature; school_both "
                "must additionally beat school_day on both metrics to "
                "justify the extra feature.",
    }
    results["complete"] = True
    METRICS_PATH.write_text(json.dumps(results, indent=2))
    print(f"\nwrote {METRICS_PATH}")

    if ship:
        name, model_kind = ship
        if (name, model_kind) not in fitted:
            print(f"refitting {name} for shipping (cached result)...",
                  flush=True)
            fitted[(name, model_kind)] = fit_rf(
                train[VARIANTS[name]].to_numpy(dtype=np.float32), y_train)
        model = fitted[(name, model_kind)]
        feats = VARIANTS[name]
        assert not V3_MODEL_PATH.exists() and not V3_SIDECAR_PATH.exists() \
            and not V3_ONNX_PATH.exists(), \
            "v3 files already exist — refusing to overwrite"
        joblib.dump(model, V3_MODEL_PATH)
        sidecar = {
            "model": model_kind,
            "model_file": V3_MODEL_PATH.name,
            "variant": name,
            "features": feats,
            "target": TARGET,
            "train_start": "2014-07-01",
            "train_end": TRAIN_END,
            "test_start": TEST_START,
            "test_end": test_end,
            "train_rows": int(len(train)),
            "test_rows": int(len(test)),
            "metrics": results["variants"][name][model_kind],
            "v2_rescored_same_holdout": v2m,
            "notes": {
                "school": "is_school_day from official CPS calendars "
                          "2014-15 through 2026-27 (features.py); "
                          "school_break included only if it beat "
                          "school_day alone on both metrics",
                "cam_code": "integer code for camera_id, fit on sorted "
                            "train cameras",
                "lag_fill": "lag_1d/roll_mean_7d/roll_mean_30d NaN "
                            "(segment starts) filled with 0",
                "latlon_fill": f"NaN lat/lon imputed with train medians "
                               f"({med_lat:.4f}, {med_lon:.4f})",
                "clip": "predictions clipped at 0",
            },
        }
        V3_SIDECAR_PATH.write_text(json.dumps(sidecar, indent=2))
        print(f"SHIPPED v3 ({name}, {model_kind}): saved {V3_MODEL_PATH} + "
              f"{V3_SIDECAR_PATH}")
        try:
            from skl2onnx import to_onnx
            import onnxruntime as ort
            X_sample = train[feats].to_numpy(dtype=np.float32)[:100]
            # NOTE: no options dict — options={"zipmap": False} raises
            # NameError for RandomForestRegressor on this skl2onnx
            # version (retrain_monthly.export_winner_onnx passes none).
            onx = to_onnx(model, X_sample)
            V3_ONNX_PATH.write_bytes(onx.SerializeToString())
            sess = ort.InferenceSession(str(V3_ONNX_PATH),
                                        providers=["CPUExecutionProvider"])
            sample = test[feats].to_numpy(dtype=np.float32)[:2000]
            onnx_pred = sess.run(None, {sess.get_inputs()[0].name: sample})[0]
            native_pred = model.predict(sample)
            diff = float(np.abs(onnx_pred.ravel() - native_pred).max())
            print(f"saved {V3_ONNX_PATH} "
                  f"({V3_ONNX_PATH.stat().st_size / 1e6:.1f} MB); "
                  f"onnx vs native max abs diff: {diff:.6f}")
            sidecar["onnx_max_abs_diff_2000_rows"] = diff
            V3_SIDECAR_PATH.write_text(json.dumps(sidecar, indent=2))
        except Exception as e:
            print(f"ONNX export skipped/failed: {type(e).__name__}: {e}")
        # Move the live pointer (v1/v2 files untouched).
        prev_live = json.loads(LIVE_POINTER.read_text())
        LIVE_POINTER.write_text(json.dumps({
            "live_version": 3,
            "joblib": V3_MODEL_PATH.name,
            "json": V3_SIDECAR_PATH.name,
            "onnx": V3_ONNX_PATH.name if V3_ONNX_PATH.exists() else None,
            "promoted_by_run": "2026-12-03-v3",
            "promoted_at": time.strftime("%Y-%m-%d %H:%M:%S"),
            "metrics": results["variants"][name][model_kind],
            "previous_live_version": prev_live.get("live_version", 2),
            "note": "v1/v2 files (redunator_brain_v1.* / v2.*) are never "
                    "overwritten; they remain the fallback.",
        }, indent=2))
        print(f"live_model.json now points at v3 "
              f"(previous live: v{prev_live.get('live_version', 2)})")
    else:
        print("NO SHIP: no school variant beat v2 on both metrics. "
              "v2 stays live; no v3 model files written.")

    print(f"total elapsed: {time.time() - t0:.0f}s")


if __name__ == "__main__":
    main()
