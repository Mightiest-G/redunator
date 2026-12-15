"""Road-closure context near a camera (audit-only).

Reads data/closures.json (scripts/fetch_closures.py, CDOT permits
pubx-yq2d). Reported in the /live/risk audit block; never changes
serving math (adjustment_applied stays False).
"""
from __future__ import annotations

import json
import math
from datetime import date
from pathlib import Path

_PATH = Path(__file__).resolve().parent / "data" / "closures.json"
_cache: dict = {}


def _load(path: Path = _PATH) -> list[dict]:
    try:
        mtime = path.stat().st_mtime
    except OSError:
        return []
    if _cache.get("mtime") != mtime:
        try:
            _cache["rows"] = json.loads(
                path.read_text()).get("closures", [])
        except (ValueError, OSError):
            _cache["rows"] = []
        _cache["mtime"] = mtime
    return _cache["rows"]


def _dist_m(lat1, lon1, lat2, lon2) -> float:
    p = math.radians
    dlat, dlon = p(lat2 - lat1), p(lon2 - lon1)
    h = (math.sin(dlat / 2) ** 2
         + math.cos(p(lat1)) * math.cos(p(lat2))
         * math.sin(dlon / 2) ** 2)
    return 6371000 * 2 * math.asin(math.sqrt(h))


def nearby_closures(lat: float, lon: float, on: date,
                    radius_m: float = 800.0,
                    limit: int = 5) -> list[dict]:
    """Active closures within radius on a date, nearest first."""
    out = []
    for c in _load():
        try:
            if not (date.fromisoformat(c["start"]) <= on
                    <= date.fromisoformat(c["end"])):
                continue
            d = _dist_m(lat, lon, c["latitude"], c["longitude"])
        except (KeyError, ValueError, TypeError):
            continue
        if d <= radius_m:
            out.append({**c, "distance_m": round(d)})
    out.sort(key=lambda c: c["distance_m"])
    return out[:limit]
