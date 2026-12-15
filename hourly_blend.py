"""Blended hourly ESTIMATE shape from four sources (2026-12-15).

Gabriel approved building this while FOIA S159055-111926 (true hourly
per-camera counts) remains unanswered. This improves the estimate; it
does NOT replace FOIA labels and nothing here is a verified win — there
is no hourly ground truth to verify against.

Sources (normalized 24-hour shapes, weekday/weekend where supported):
  1. report    CDOT 2024 annual report, red-light tickets by time of
               day (citywide, real ticket data). Weight 0.45 — heaviest
               because it is the only source that measures tickets.
  2. traffic   Chicago Traffic Tracker congestion by segment
               (kf7e-cur8/4g9f-3jbs family; feed dead 2026-04-30,
               shape is historical): per-camera segment slowness share.
               Weight 0.30. Slowness varies modestly by hour, so its
               effective influence is smaller than the nominal weight.
  3. crash     Crashes within 200 m of each camera (85ca-t3if),
               Dirichlet-smoothed (K=30) toward the citywide shape.
               Weight 0.15 — location-specific but noisy/sparse.
  4. rideshare TNP trip pickups by community area (demand_profiles).
               Weight 0.10 — neighborhood rhythm, skews nightlife/downtown.

Weights sum to 1. A missing local signal drops out and the remaining
weights renormalize proportionally (never silently: build logs counts).
The blended shape is renormalized to sum to exactly 1, so hourly values
scaled by a daily total sum to that daily total exactly.

Serving: exposed as hourly_risk method="blend", OPT-IN only. The
default serving path, model version and adjustment_applied=False are
unchanged; flipping the default is Gabriel's call, like the serving
flip. When FOIA hourly data lands, it becomes training labels and this
blend becomes the baseline it must beat.
"""
from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pandas as pd

ROOT = Path(__file__).resolve().parent
PROCESSED = ROOT / "data" / "hourly" / "processed"
BLEND_PATH = PROCESSED / "blended_profiles.parquet"
REPORT_JSON = ROOT / "data" / "hourly" / "cdot_report_2024.json"

# Documented weights — see module docstring for reasoning per source.
WEIGHTS = {"report": 0.45, "traffic": 0.30, "crash": 0.15,
           "rideshare": 0.10}
CRASH_PRIOR_K = 30.0  # same Dirichlet prior as hourly_model profiles


def normalize(shape) -> np.ndarray:
    """Return shape as a 24-vector summing to exactly 1 (residual on peak)."""
    v = np.clip(np.asarray(shape, dtype=float), 0, None)
    if v.shape != (24,) or v.sum() <= 0:
        raise ValueError(f"bad hourly shape: {v.shape} sum={v.sum()}")
    v = v / v.sum()
    v[int(np.argmax(v))] += 1.0 - float(v.sum())
    return v


def blend_shapes(shapes: dict, weights: dict | None = None) -> np.ndarray:
    """Weighted blend of normalized shapes; None entries drop out and the
    remaining weights renormalize proportionally."""
    w = dict(WEIGHTS if weights is None else weights)
    avail = {k: normalize(s) for k, s in shapes.items()
             if s is not None and k in w}
    if not avail:
        raise ValueError("no shapes available to blend")
    total_w = sum(w[k] for k in avail)
    out = sum((w[k] / total_w) * s for k, s in avail.items())
    return normalize(out)


def report_shape() -> np.ndarray:
    """CDOT 2024 citywide red-light ticket shape (digitized, see JSON)."""
    data = json.loads(REPORT_JSON.read_text())
    return normalize(data["hourly_bar_heights_px"])


_cache: pd.DataFrame | None = None


def _load() -> pd.DataFrame | None:
    global _cache
    if _cache is None and BLEND_PATH.exists():
        _cache = pd.read_parquet(BLEND_PATH)
    return _cache


def blend_weights(camera_id: str, date) -> np.ndarray | None:
    """24 blended weights for camera/day-type, or None if artifact absent.
    Unknown cameras get the citywide blended shape (camera_id 'citywide')."""
    df = _load()
    if df is None:
        return None
    day_type = "weekend" if pd.Timestamp(date).dayofweek >= 5 else "weekday"
    for cam in (str(camera_id), "citywide"):
        sub = df[(df.camera_id.astype(str) == cam)
                 & (df.day_type == day_type)].sort_values("hour")
        if len(sub) == 24:
            return normalize(sub.weight.to_numpy())
    return None
