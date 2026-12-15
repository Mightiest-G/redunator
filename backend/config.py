"""Redunator Phase 3 backend — configuration (Worker A: core app).

All settings come from environment variables with safe defaults so a
local run needs no Postgres/Redis and no keys.
"""
from __future__ import annotations

import os
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parent.parent
BACKEND_DIR = Path(__file__).resolve().parent

# --- Model pointer -----------------------------------------------------------
# The backend NEVER hardcodes a model version: it reads live_model.json
# (project root) and resolves the filenames it names. A monthly retrain
# promotes by writing versioned redunator_brain_vN.* files and moving
# this pointer; the service notices the pointer file changing (mtime)
# and reloads. For tests, point REDUNATOR_LIVE_MODEL at a COPY.
LIVE_MODEL_PATH = Path(os.environ.get(
    "REDUNATOR_LIVE_MODEL", str(PROJECT_ROOT / "live_model.json")))

# --- Data files --------------------------------------------------------------
# Serving table (build_serving_parquet.py): the 19 columns the serving
# path reads. The full 23-column table is the training artifact and is
# never loaded at serving time.
FEATURES_PATH = PROJECT_ROOT / "data" / "processed" / "red_light_features_serving.parquet"
PROFILES_PATH = PROJECT_ROOT / "data" / "processed" / "camera_profiles.csv"
SEGMENT_MAP_PATH = (PROJECT_ROOT / "data" / "hourly" / "processed"
                    / "camera_segment_map.csv")
RISK_THRESHOLDS_PATH = PROJECT_ROOT / "data" / "processed" / "risk_thresholds.json"
# Speed-camera profiles (build_speed_camera_profiles.py, dataset
# hhkd-xvj4): observed historical averages, NOT model predictions.
SPEED_PROFILES_PATH = (PROJECT_ROOT / "data" / "processed"
                       / "speed_camera_profiles.csv")
CRASHES_PATH = (PROJECT_ROOT / "data" / "hourly" / "raw"
                / "crashes_20250101_20261029.csv")

# --- Risk bands / scores (Phase 2, REPORT.md §2; hourly bands Phase 1 item 2)
DAILY_BAND_LOW_MAX = 4.0    # LOW < 4, MEDIUM 4-<10, HIGH >= 10 /day
DAILY_BAND_HIGH_MIN = 10.0
DAILY_SCORE_SCALE = 35.0    # risk_score = clip(daily_prediction / 35, 0, 1)
HOURLY_BAND_LOW_MAX = 0.1   # LOW < 0.1, MEDIUM 0.1-<0.5, HIGH >= 0.5 /hour
HOURLY_BAND_HIGH_MIN = 0.5

# --- Speed-camera bands (observed avg violations/day, NOT predictions) -----
# Speed volumes run ~5-10x red-light volumes, so the red-light daily
# bands (LOW <4, HIGH >=10) would label almost every speed camera HIGH
# and say nothing. These thresholds come from the observed distribution
# of per-camera calendar-day means over 2026-04-11..2026-10-07 (212
# cameras, build_speed_camera_profiles.py): p25=7.3, median=18.7,
# p75=52.7, p90=96.3, p95=163.5. LOW <10 (~bottom third),
# MEDIUM 10-<50, HIGH >=50 (~top quartile). Score scale /150 puts
# ~p94 at 1.0. A speed HIGH is NOT comparable to a red-light HIGH;
# the API note and app label say so wherever bands are shown.
SPEED_BAND_LOW_MAX = 10.0
SPEED_BAND_HIGH_MIN = 50.0
SPEED_SCORE_SCALE = 150.0

# --- Nearest-camera lookup ---------------------------------------------------
# Max distance (metres) for a lat/lon-only request to resolve to a camera.
# Beyond this the endpoint returns 404 (documented behaviour).
MAX_NEAREST_M = float(os.environ.get("REDUNATOR_MAX_NEAREST_M", "2000"))

# --- Rate limiting (SDD: 100 req/min per client, in-memory) ------------------
# /health, /docs, /openapi.json and /redoc are EXEMPT.
RATE_LIMIT_PER_MIN = int(os.environ.get("REDUNATOR_RATE_LIMIT_PER_MIN", "100"))

# --- CORS (Flutter app) ------------------------------------------------------
# The API serves a NATIVE Flutter app only — there is NO web client, so
# no browser has a legitimate cross-origin reason to call this API.
# Default: NO origins are allowed (an empty allow-list), so browser
# cross-origin requests are denied. To allow a specific web origin
# later (e.g. a future admin dashboard), set REDUNATOR_CORS_ORIGINS
# to a comma-separated list of exact origins.
_DEFAULT_ORIGINS: list[str] = []
CORS_ORIGINS = [o.strip() for o in os.environ.get(
    "REDUNATOR_CORS_ORIGINS", ",".join(_DEFAULT_ORIGINS)).split(",") if o.strip()]

# --- Misc --------------------------------------------------------------------
HOST = os.environ.get("REDUNATOR_HOST", "127.0.0.1")
PORT = int(os.environ.get("REDUNATOR_PORT", "8000"))
# Confidence is a heuristic, NOT a calibrated probability (see predict.py).
CONFIDENCE_MODEL = 0.90       # daily prediction scored from a feature row
CONFIDENCE_PRE_TEST_MEAN = 0.60
CONFIDENCE_CITYWIDE_MEAN = 0.40
MAX_BATCH_ITEMS = 100
MAX_TREND_DAYS = 366
