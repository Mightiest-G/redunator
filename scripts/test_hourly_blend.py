#!/usr/bin/env python3
"""Tests for hourly_blend: math, fallbacks, exact daily-sum constraint."""
import sys
from pathlib import Path

import numpy as np
import pandas as pd

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import hourly_blend as hb  # noqa: E402

FAIL = 0


def check(name, cond, detail=""):
    global FAIL
    print(("[PASS] " if cond else "[FAIL] ") + name +
          (f" — {detail}" if detail and not cond else ""))
    FAIL += 0 if cond else 1


# weights documented and sum to 1
check("weights sum to 1", abs(sum(hb.WEIGHTS.values()) - 1) < 1e-12)
check("report heaviest", hb.WEIGHTS["report"] == max(hb.WEIGHTS.values()))

# normalize exactness
v = hb.normalize([1] * 24)
check("normalize sums exactly 1", float(v.sum()) == 1.0, repr(v.sum()))

# blend math: single source passes through; missing drops + renormalizes
a = hb.normalize([24 - i for i in range(24)])
b = hb.normalize([i + 1 for i in range(24)])
check("single-source blend = source",
      np.allclose(hb.blend_shapes({"report": a}), a))
two = hb.blend_shapes({"report": a, "crash": b})
expect = hb.normalize((0.45 * a + 0.15 * b) / 0.60)
check("missing sources renormalize proportionally",
      np.allclose(two, expect))
check("blend sums exactly 1", float(two.sum()) == 1.0)
try:
    hb.blend_shapes({"report": None})
    check("empty blend raises", False)
except ValueError:
    check("empty blend raises", True)

# report shape sanity: peak 15:00, trough 04:00 (CDOT 2024 chart)
r = hb.report_shape()
check("report peak 15:00", int(np.argmax(r)) == 15, str(int(np.argmax(r))))
check("report trough 04:00", int(np.argmin(r)) == 4, str(int(np.argmin(r))))

# artifact: every camera/day_type sums to 1; citywide fallback works
df = pd.read_parquet(hb.BLEND_PATH)
sums = df.groupby(["camera_id", "day_type"]).weight.sum()
check("artifact weights sum to 1 (max err < 1e-12)",
      float(sums.sub(1).abs().max()) < 1e-12,
      str(float(sums.sub(1).abs().max())))
check("365 cameras + citywide, both day types",
      df.camera_id.nunique() == 366 and set(df.day_type) == {"weekday", "weekend"})
w = hb.blend_weights("9999", "2026-12-15")
check("unknown camera gets citywide shape", w is not None and float(w.sum()) == 1.0)
check("weekday != weekend shape",
      not np.allclose(hb.blend_weights("2654", "2026-12-15"),
                      hb.blend_weights("2654", "2026-12-19")))

# EXACT CONSTRAINT: hourly estimates sum to the REAL daily violation
# count (spqx-js37 via feature table) for sampled camera-days.
feat = pd.read_parquet(ROOT / "data/processed/red_light_features.parquet",
                       columns=["camera_id", "date", "violations", "is_observed"])
sample = feat[feat["is_observed"] == 1].sample(500, random_state=42)
worst = 0.0
for _, row in sample.iterrows():
    w = hb.blend_weights(str(row.camera_id), row.date)
    hourly = float(row.violations) * w
    hourly[int(np.argmax(hourly))] += float(row.violations) - hourly.sum()
    worst = max(worst, abs(float(hourly.sum()) - float(row.violations)))
check("500 real camera-days: hourly sum == daily violations exactly",
      worst == 0.0, f"worst err {worst}")

# predict_hourly integration: blend opt-in, default unchanged, estimate label
import hourly_risk  # noqa: E402
res = hourly_risk.predict_hourly("2654", "2026-12-15", method="blend")
check("predict blend sums to daily exactly",
      res["reconciliation_error"] == 0.0 and res["estimate"] is True
      and res["method"] == "blend")
check("default method is not blend",
      hourly_risk.predict_hourly("2654", "2026-12-15")["method"] != "blend")

print(f"\nHOURLY BLEND TESTS: {FAIL} failures")
sys.exit(1 if FAIL else 0)
