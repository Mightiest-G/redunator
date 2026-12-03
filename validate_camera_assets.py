#!/usr/bin/env python3
"""Validate the red-light camera asset file (thvf-6diy) and measure how
well it joins to the violation datasets.

Checks:
  1. Asset file shape: row count, columns, nulls.
  2. Coordinate sanity: latitude/longitude present, numeric, inside
     Chicago bounds (lat 41.6-42.1, lon -87.9--87.5).
  3. Joinability to the red-light violations (spqx-js37): the asset
     file has NO camera_id, so candidate keys are tested empirically
     and the match rate of each is reported — (a) INTERSECTION string,
     (b) ADDRESS string, (c) coordinate proximity (nearest asset point
     to each camera's mean violation coords). The violation file's
     INTERSECTION values ("IRVING PARK AND CALIFORNIA") and the asset
     file's INTERSECTION values ("744 W Fullerton Ave", i.e. a street
     address) are DIFFERENT formats, so (a) is expected to be weak;
     nothing is assumed — the numbers decide.
  4. Both directions of the join: violation cameras with no asset
     match, and asset rows with no violation rows.
  5. The 4 red-light cameras that never have coordinates anywhere in
     the violation file (1623, 2552, 2592, 2662 per INGEST_SUMMARY.md):
     does the asset file cover them? Does the manual supplement
     (data/camera_coords_manual.csv, Track 2 geocoding) cover them?
  6. Speed cameras (hhkd-xvj4): the speed file has no INTERSECTION
     column and the asset file has no camera_id, so there is no join
     key by design — reported, not forced.

Coordinate agreement: where both sources have coordinates for the
same intersection/camera, the haversine distance between the asset
point and the violation mean point is reported (mean / max / count
> 100 m).

Usage:
  python validate_camera_assets.py [--json PATH]
Writes data/raw/camera_assets_stats.json by default and prints the
full human-readable report. Exit 0 when the asset file is readable
and non-empty; exit 1 on a hard failure (unreadable file, zero rows,
or zero usable coordinates).
"""
import argparse
import json
import math
import os
import re
import sys
from collections import Counter, defaultdict

import pandas as pd

REPO = os.path.dirname(os.path.abspath(__file__))
RAW = os.path.join(REPO, "data", "raw")
ASSETS = os.path.join(RAW, "red_light_camera_locations.csv")
RED_LIGHT = os.path.join(RAW, "red_light_violations.csv")
SPEED = os.path.join(RAW, "speed_violations.csv")
MANUAL = os.path.join(REPO, "data", "camera_coords_manual.csv")
DEFAULT_JSON = os.path.join(RAW, "camera_assets_stats.json")

CHUNK = 200_000
LAT_MIN, LAT_MAX = 41.6, 42.1
LON_MIN, LON_MAX = -87.9, -87.5

# Street-type words stripped when comparing address strings.
STREET_TYPES = {
    "ST", "STREET", "AVE", "AVENUE", "RD", "ROAD", "BLVD", "BOULEVARD",
    "DR", "DRIVE", "LN", "LANE", "CT", "COURT", "PL", "PLACE", "TER",
    "TERRACE", "PKWY", "PARKWAY", "HWY", "HIGHWAY",
}

# Cut-off tails of street-type words produced by the violation file's
# 25-char address truncation (e.g. "ROA" for "ROAD", "PARKWA" for
# "PARKWAY"). Only these explicit tokens are dropped; "PARK" is a
# street name (Irving Park) and is kept.
TRUNCATED_TYPES = {
    "ROA", "STREE", "STRE", "AVENU", "AVE", "BOULEV", "BOUL", "PARKWA",
    "DRIV", "TERRAC", "TERR", "COUR", "COU", "LAN", "PLAC", "PKW",
}


def norm_text(s):
    """Upper-case, collapse whitespace, strip punctuation."""
    if s is None or (isinstance(s, float) and math.isnan(s)):
        return ""
    s = str(s).upper()
    s = re.sub(r"[^A-Z0-9 ]", " ", s)
    return re.sub(r"\s+", " ", s).strip()


def norm_address(s):
    """Address key: normalized text, street-type suffix dropped, and
    truncated to 25 chars — the violation file's ADDRESS column is
    truncated at 25 chars in the source export (see INGEST_SUMMARY.md),
    which also cuts street-type words mid-word ("ROA", "STREE",
    "PARKWA"). A trailing token found in TRUNCATED_TYPES is the cut-off
    tail of a street type and is dropped, so "2800 W IRVING PARK ROA"
    and "2800 W Irving Park Rd" both key as "2800 W IRVING PARK".
    ("PARK" itself is NOT treated as a truncated type — it is a real
    street name, e.g. Irving Park — so the map is explicit, not a
    prefix test.)"""
    t = norm_text(s)
    parts = t.split(" ")
    while parts:
        last = parts[-1]
        if last in STREET_TYPES or last in TRUNCATED_TYPES:
            parts.pop()
        else:
            break
    return " ".join(parts)[:25].strip()


def haversine_m(lat1, lon1, lat2, lon2):
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dphi = math.radians(lat2 - lat1)
    dlmb = math.radians(lon2 - lon1)
    a = (math.sin(dphi / 2.0) ** 2
         + math.cos(p1) * math.cos(p2) * math.sin(dlmb / 2.0) ** 2)
    return 2.0 * r * math.asin(math.sqrt(min(1.0, a)))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--json", default=DEFAULT_JSON,
                    help="where to write the JSON stats "
                         "(default: data/raw/camera_assets_stats.json)")
    args = ap.parse_args()

    stats = {"asset_file": os.path.basename(ASSETS)}
    problems = []

    # --- 1. asset file shape -------------------------------------------
    if not os.path.exists(ASSETS):
        print(f"FAIL: asset file not found: {ASSETS}")
        return 1
    assets = pd.read_csv(ASSETS, dtype=str, keep_default_na=True)
    assets.columns = [c.strip().lower().replace(" ", "_")
                      for c in assets.columns]
    stats["rows"] = int(len(assets))
    stats["columns"] = list(assets.columns)
    stats["size_bytes"] = os.path.getsize(ASSETS)
    stats["nulls"] = {c: int(assets[c].isna().sum())
                      for c in assets.columns}
    print(f"Asset file: {ASSETS} ({stats['size_bytes']:,} bytes)")
    print(f"Rows: {stats['rows']}  Columns: {stats['columns']}")
    print(f"Nulls: {stats['nulls']}")
    if len(assets) == 0:
        print("FAIL: asset file has zero rows")
        return 1

    # --- 1b. manual supplement (Track 2 geocoding, 2026-12-03) -------
    # Hand-geocoded coordinates for the cameras that never have
    # coordinates anywhere (1623, 2552, 2592, 2662). Read alongside
    # the asset file; a missing file means no supplement, never an
    # error. Only rows inside Chicago bounds are trusted.
    manual: dict[str, dict] = {}
    if os.path.exists(MANUAL):
        mdf = pd.read_csv(MANUAL, dtype=str, keep_default_na=True,
                          comment="#")
        for _, row in mdf.iterrows():
            try:
                mlat, mlon = float(row["latitude"]), float(row["longitude"])
            except (KeyError, TypeError, ValueError):
                continue
            if not (LAT_MIN <= mlat <= LAT_MAX
                    and LON_MIN <= mlon <= LON_MAX):
                print(f"  MANUAL IGNORED (out of bounds): "
                      f"{row.get('camera_id')} {mlat},{mlon}")
                continue
            manual[str(row["camera_id"]).strip()] = {
                "lat": mlat, "lon": mlon,
                "intersection": row.get("intersection") or "",
                "address": row.get("address") or "",
                "source": row.get("source") or "",
                "confidence": row.get("confidence") or "",
            }
        print(f"Manual supplement: {MANUAL} "
              f"({len(manual)} cameras: {sorted(manual)})")
    else:
        print("Manual supplement: not present (no manual coords)")
    stats["manual_supplement"] = {
        "file": os.path.basename(MANUAL),
        "cameras": sorted(manual),
        "count": len(manual),
    }

    # --- 2b. go-live dates + approaches (useful for the new-camera path)
    go_live = pd.to_datetime(assets["go_live_date"], errors="coerce")
    stats["go_live_date"] = {
        "min": None if go_live.isna().all() else str(go_live.min().date()),
        "max": None if go_live.isna().all() else str(go_live.max().date()),
        "missing": int(go_live.isna().sum()),
    }
    stats["first_approach_counts"] = {
        str(k): int(v)
        for k, v in assets["first_approach"].value_counts().items()
    }
    stats["rows_with_second_approach"] = int(
        assets["second_approach"].notna().sum())
    stats["rows_with_third_approach"] = int(
        assets["third_approach"].notna().sum())
    print(f"Go-live dates: {stats['go_live_date']['min']} .. "
          f"{stats['go_live_date']['max']} "
          f"({stats['go_live_date']['missing']} missing); "
          f"first approaches: {stats['first_approach_counts']}; "
          f"rows with 2nd approach: "
          f"{stats['rows_with_second_approach']}, 3rd: "
          f"{stats['rows_with_third_approach']}")

    # --- 2. coordinate sanity ------------------------------------------
    lat = pd.to_numeric(assets["latitude"], errors="coerce")
    lon = pd.to_numeric(assets["longitude"], errors="coerce")
    stats["coords"] = {
        "lat_missing_or_nonnumeric": int(lat.isna().sum()),
        "lon_missing_or_nonnumeric": int(lon.isna().sum()),
    }
    good = lat.notna() & lon.notna()
    in_bounds = good & lat.between(LAT_MIN, LAT_MAX) \
        & lon.between(LON_MIN, LON_MAX)
    stats["coords"]["in_chicago_bounds"] = int(in_bounds.sum())
    stats["coords"]["out_of_bounds"] = int((good & ~in_bounds).sum())
    stats["coords"]["lat_range"] = [float(lat.min()), float(lat.max())]
    stats["coords"]["lon_range"] = [float(lon.min()), float(lon.max())]
    print(f"Coords: {stats['coords']['in_chicago_bounds']} in bounds "
          f"(lat {LAT_MIN}-{LAT_MAX}, lon {LON_MIN}-{LON_MAX}), "
          f"{stats['coords']['out_of_bounds']} out of bounds, "
          f"{stats['coords']['lat_missing_or_nonnumeric']} missing lat, "
          f"{stats['coords']['lon_missing_or_nonnumeric']} missing lon")
    for _, row in assets[good & ~in_bounds].iterrows():
        print(f"  OUT OF BOUNDS: {row['intersection']!r} "
              f"lat={row['latitude']} lon={row['longitude']}")
        problems.append(f"out-of-bounds: {row['intersection']}")
    if int(in_bounds.sum()) == 0:
        print("FAIL: zero usable coordinates in asset file")
        return 1

    # Asset lookup tables (only rows with usable coords for proximity).
    assets["lat_f"] = lat
    assets["lon_f"] = lon
    asset_pts = [(r["intersection"], float(r["lat_f"]), float(r["lon_f"]))
                 for _, r in assets[in_bounds].iterrows()]
    asset_inter_norm = {norm_text(v): v
                        for v in assets["intersection"].dropna()}
    asset_addr_norm = {norm_address(v): v
                       for v in assets["intersection"].dropna()}
    stats["distinct_asset_intersections"] = len(asset_inter_norm)
    stats["distinct_asset_addresses_norm"] = len(asset_addr_norm)
    print(f"Distinct asset intersections: {len(asset_inter_norm)} "
          f"(rows: {len(assets)})")

    # --- 2c. asset-row clustering: ~2 rows per intersection? -----------
    # The file has one row per camera approach, so two rows at the same
    # intersection (different corners/approaches) sit metres apart.
    # Counting near-twins tells us how many distinct intersections the
    # file actually covers vs the 183 in the violation file.
    pts = [(float(r["lat_f"]), float(r["lon_f"]))
           for _, r in assets[in_bounds].iterrows()]
    twins = 0
    for i, (la1, lo1) in enumerate(pts):
        if any(j != i and haversine_m(la1, lo1, la2, lo2) < 100
               for j, (la2, lo2) in enumerate(pts)):
            twins += 1
    stats["asset_clustering"] = {
        "rows_with_another_asset_row_within_100m": twins,
        "implied_distinct_intersections_approx": len(pts) - twins // 2,
    }
    print(f"Asset clustering: {twins}/{len(pts)} rows have another asset "
          f"row within 100 m (~{len(pts) - twins // 2} distinct "
          f"intersections; the violation file has 183 — the gap is "
          f"measured in section 4)")

    # --- 3. red-light violations: per-camera identity ------------------
    cam_inter = defaultdict(Counter)   # camera_id -> Counter(intersection)
    cam_addr = defaultdict(Counter)    # camera_id -> Counter(address)
    cam_lat = defaultdict(lambda: [0.0, 0])  # camera_id -> [lat_sum, n]
    cam_lon = defaultdict(lambda: [0.0, 0])
    viol_inter_cams = defaultdict(set)  # norm intersection -> camera_ids
    viol_inter_rows = Counter()
    red_rows = 0
    red_cams = set()
    for chunk in pd.read_csv(RED_LIGHT, chunksize=CHUNK, low_memory=False,
                             dtype=str, keep_default_na=True,
                             usecols=["camera_id", "intersection",
                                      "address", "latitude", "longitude"]):
        red_rows += len(chunk)
        for cam, inter, addr, la, lo in zip(
                chunk["camera_id"], chunk["intersection"],
                chunk["address"], chunk["latitude"], chunk["longitude"]):
            if cam is None or (isinstance(cam, float)
                               and math.isnan(cam)):
                continue
            try:
                cam_key = str(int(float(cam)))
            except (TypeError, ValueError):
                cam_key = str(cam).strip()
            red_cams.add(cam_key)
            ni = norm_text(inter)
            if ni:
                cam_inter[cam_key][ni] += 1
                viol_inter_cams[ni].add(cam_key)
                viol_inter_rows[ni] += 1
            na = norm_address(addr)
            if na:
                cam_addr[cam_key][na] += 1
            try:
                la_f, lo_f = float(la), float(lo)
            except (TypeError, ValueError):
                continue
            if math.isnan(la_f) or math.isnan(lo_f):
                continue
            cam_lat[cam_key][0] += la_f
            cam_lat[cam_key][1] += 1
            cam_lon[cam_key][0] += lo_f
            cam_lon[cam_key][1] += 1
        print(f"[red_light] ... {red_rows:,} rows", flush=True)
    stats["red_light"] = {
        "rows_scanned": red_rows,
        "distinct_camera_ids": len(red_cams),
        "distinct_intersections": len(viol_inter_cams),
        "cameras_never_with_coords": sorted(
            c for c in red_cams if cam_lat[c][1] == 0),
    }
    print(f"Red-light violations: {red_rows:,} rows, "
          f"{len(red_cams)} cameras, "
          f"{len(viol_inter_cams)} distinct intersections")
    print(f"Cameras never with coords in violations: "
          f"{stats['red_light']['cameras_never_with_coords']}")

    # --- 3a. join by INTERSECTION string -------------------------------
    def modal(counter):
        return counter.most_common(1)[0][0] if counter else ""

    modal_inter_match = [c for c in red_cams
                         if modal(cam_inter[c]) in asset_inter_norm]
    any_inter_match = [c for c in red_cams
                       if any(i in asset_inter_norm
                              for i in cam_inter[c])]
    stats["join_intersection_string"] = {
        "cameras_modal_intersection_matches": len(modal_inter_match),
        "cameras_any_intersection_matches": len(any_inter_match),
        "cameras_total": len(red_cams),
        "match_rate_modal": (len(modal_inter_match) / len(red_cams)
                             if red_cams else 0.0),
        "violation_intersections_with_no_asset_row":
            len([i for i in viol_inter_cams
                 if i not in asset_inter_norm]),
        "asset_intersections_with_no_violation_rows":
            len([i for i in asset_inter_norm
                 if i not in viol_inter_cams]),
    }
    print(f"Join by INTERSECTION string: modal match "
          f"{len(modal_inter_match)}/{len(red_cams)} "
          f"({stats['join_intersection_string']['match_rate_modal']:.1%}), "
          f"any-intersection match {len(any_inter_match)}/{len(red_cams)}")

    # --- 3b. join by ADDRESS string ------------------------------------
    modal_addr_match = [c for c in red_cams
                        if modal(cam_addr[c]) in asset_addr_norm]
    any_addr_match = [c for c in red_cams
                      if any(a in asset_addr_norm
                             for a in cam_addr[c])]
    stats["join_address_string"] = {
        "cameras_modal_address_matches": len(modal_addr_match),
        "cameras_any_address_matches": len(any_addr_match),
        "cameras_total": len(red_cams),
        "match_rate_modal": (len(modal_addr_match) / len(red_cams)
                             if red_cams else 0.0),
    }
    print(f"Join by ADDRESS string (normalized, 25-char truncated): "
          f"modal match {len(modal_addr_match)}/{len(red_cams)} "
          f"({stats['join_address_string']['match_rate_modal']:.1%}), "
          f"any-address match {len(any_addr_match)}/{len(red_cams)}")

    # --- 3c. join by coordinate proximity ------------------------------
    prox_match = {}   # camera_id -> (asset intersection, dist_m)
    for c in red_cams:
        if cam_lat[c][1] == 0:
            continue
        mlat = cam_lat[c][0] / cam_lat[c][1]
        mlon = cam_lon[c][0] / cam_lon[c][1]
        best, best_d = None, None
        for inter, alat, alon in asset_pts:
            d = haversine_m(mlat, mlon, alat, alon)
            if best_d is None or d < best_d:
                best, best_d = inter, d
        prox_match[c] = (best, best_d)
    within = {thr: sum(1 for _, d in prox_match.values() if d <= thr)
              for thr in (25, 50, 100, 250)}
    stats["join_proximity"] = {
        "cameras_with_coords": len(prox_match),
        "within_25m": within[25],
        "within_50m": within[50],
        "within_100m": within[100],
        "within_250m": within[250],
        "match_rate_within_100m": (within[100] / len(prox_match)
                                   if prox_match else 0.0),
    }
    print(f"Join by coordinate proximity: "
          f"{within[25]} within 25m, {within[50]} within 50m, "
          f"{within[100]} within 100m, {within[250]} within 250m "
          f"(of {len(prox_match)} cameras with coords)")

    # --- 4. unmatched, both directions ---------------------------------
    # Recommended key = proximity (100 m); fall back to address string.
    covered = {c for c, (_, d) in prox_match.items() if d <= 100}
    covered |= set(any_addr_match)
    # Manual supplement: a camera hand-geocoded in
    # data/camera_coords_manual.csv is located, even though the asset
    # file has no row for it (that is the point of the supplement).
    manual_covered = {c for c in red_cams if c in manual}
    covered |= manual_covered
    stats["manual_supplement"]["cameras_rescued"] = sorted(manual_covered)
    stats["manual_supplement"]["cameras_rescued_count"] = \
        len(manual_covered)
    if manual_covered:
        print(f"Manual supplement rescues {len(manual_covered)} "
              f"cameras: {sorted(manual_covered)}")
    uncovered_cams = sorted(set(red_cams) - covered)
    stats["unmatched"] = {
        "violation_cameras_with_no_asset_match": uncovered_cams,
        "count_violation_cameras_with_no_asset_match": len(uncovered_cams),
    }
    print(f"\nViolation cameras with NO asset match "
          f"(proximity<=100m OR address): {len(uncovered_cams)}")
    for c in uncovered_cams:
        print(f"  camera {c}: modal intersection "
              f"{modal(cam_inter[c])!r}, modal address "
              f"{modal(cam_addr[c])!r}, "
              f"prox_dist="
              f"{prox_match.get(c, (None, None))[1]}")
    # How far away is the nearest asset point for the unmatched?
    far = sorted((prox_match[c][1] for c in uncovered_cams
                  if c in prox_match and prox_match[c][1] is not None))
    if far:
        stats["unmatched"]["nearest_asset_distance_m"] = {
            "min": far[0],
            "median": far[len(far) // 2],
            "max": far[-1],
            "cameras_with_coords": len(far),
        }
        print(f"  nearest-asset distance for unmatched cameras with "
              f"coords (n={len(far)}): min {far[0]:.0f} m, median "
              f"{far[len(far) // 2]:.0f} m, max {far[-1]:.0f} m")

    viol_inter_set = set(viol_inter_cams)
    asset_no_viol = sorted(v for v in asset_inter_norm
                           if v not in viol_inter_set)
    # Asset rows whose ADDRESS-normalized form never appears in any
    # violation address either (the stricter "no violation rows" test).
    viol_addr_set = set()
    for c in red_cams:
        viol_addr_set.update(cam_addr[c].keys())
    asset_no_viol_addr = sorted(v for v in asset_addr_norm
                                if v not in viol_addr_set)
    stats["unmatched"]["asset_intersections_with_no_violation_rows"] = \
        asset_no_viol
    stats["unmatched"]["count_asset_intersections_with_no_violation_rows"] = \
        len(asset_no_viol)
    stats["unmatched"]["asset_addresses_with_no_violation_address"] = \
        asset_no_viol_addr
    stats["unmatched"]["count_asset_addresses_with_no_violation_address"] = \
        len(asset_no_viol_addr)
    print(f"Asset intersections with NO violation rows (string match): "
          f"{len(asset_no_viol)}")
    for v in asset_no_viol:
        print(f"  asset only: {asset_inter_norm[v]!r}")
    print(f"Asset addresses with NO matching violation address: "
          f"{len(asset_no_viol_addr)}")

    # --- 5. the 4 coordinate-less cameras ------------------------------
    coordless = stats["red_light"]["cameras_never_with_coords"]
    coordless_detail = {}
    for c in coordless:
        mi = modal(cam_inter[c])
        ma = modal(cam_addr[c])
        coordless_detail[c] = {
            "modal_intersection": mi,
            "modal_address": ma,
            "intersection_in_assets": mi in asset_inter_norm,
            "address_in_assets": ma in asset_addr_norm,
            "asset_coords": None,
            "manual_coords": ([manual[c]["lat"], manual[c]["lon"]]
                              if c in manual else None),
            "manual_intersection": (manual[c]["intersection"]
                                    if c in manual else None),
            "manual_confidence": (manual[c]["confidence"]
                                  if c in manual else None),
        }
        if ma in asset_addr_norm:
            row = assets[assets["intersection"]
                         == asset_addr_norm[ma]].iloc[0]
            coordless_detail[c]["asset_coords"] = [
                float(row["lat_f"]), float(row["lon_f"])]
    stats["coordless_cameras"] = coordless_detail
    print("\nCoordinate-less cameras (never any lat/lon in violations):")
    for c, d in coordless_detail.items():
        print(f"  camera {c}: intersection {d['modal_intersection']!r}, "
              f"address {d['modal_address']!r}, "
              f"in assets by intersection={d['intersection_in_assets']}, "
              f"by address={d['address_in_assets']}, "
              f"asset coords={d['asset_coords']}, "
              f"manual coords={d['manual_coords']} "
              f"({d['manual_confidence']})")

    # --- coordinate agreement (both sources, same camera) ------------
    # Via the ADDRESS join: for each camera with at least one address
    # matching an asset address, haversine distance between that asset
    # point and the camera's mean violation coords. (The
    # INTERSECTION-string join found nothing, so it cannot be used for
    # this comparison. The MODAL address per camera is usually the
    # opposite corner from the asset row's address — different street
    # number — which is why the modal-address match is only 3/365
    # while the any-address match is 298/365; the agreement check
    # therefore uses any matched address, not just the modal one.)
    asset_by_addr = {}
    for _, row in assets[in_bounds].iterrows():
        asset_by_addr.setdefault(norm_address(row["intersection"]),
                                 (float(row["lat_f"]),
                                  float(row["lon_f"])))
    agree = []
    for c in red_cams:
        if cam_lat[c][1] == 0:
            continue
        matched = [a for a in cam_addr[c] if a in asset_by_addr]
        if not matched:
            continue
        alat, alon = asset_by_addr[matched[0]]
        agree.append((c, haversine_m(cam_lat[c][0] / cam_lat[c][1],
                                      cam_lon[c][0] / cam_lon[c][1],
                                      alat, alon)))
    if agree:
        ds = [d for _, d in agree]
        ds_sorted = sorted(ds)
        stats["coordinate_agreement"] = {
            "method": "address join (any matched address) vs violation "
                      "mean coords",
            "cameras_compared": len(agree),
            "mean_distance_m": sum(ds) / len(ds),
            "median_distance_m": ds_sorted[len(ds) // 2],
            "max_distance_m": max(ds),
            "over_100m": sum(1 for d in ds if d > 100),
        }
        print(f"\nCoordinate agreement (asset vs violation mean, address "
              f"join): n={len(agree)}, mean "
              f"{stats['coordinate_agreement']['mean_distance_m']:.1f} m, "
              f"median "
              f"{stats['coordinate_agreement']['median_distance_m']:.1f} m, "
              f"max {stats['coordinate_agreement']['max_distance_m']:.1f} m, "
              f"{stats['coordinate_agreement']['over_100m']} over 100 m")
        for c, d in sorted(agree, key=lambda t: -t[1])[:10]:
            if d > 100:
                print(f"  {d:8.1f} m  camera {c} "
                      f"({modal(cam_inter[c])!r})")
    else:
        stats["coordinate_agreement"] = {"cameras_compared": 0}
        print("\nCoordinate agreement: no cameras compared "
              "(address join found nothing)")

    # --- 6. speed cameras: no join key by design -----------------------
    speed_cams = set()
    speed_rows = 0
    for chunk in pd.read_csv(SPEED, chunksize=CHUNK, low_memory=False,
                             dtype=str, keep_default_na=True,
                             usecols=["camera_id"]):
        speed_rows += len(chunk)
        speed_cams.update(chunk["camera_id"].dropna().unique().tolist())
        print(f"[speed] ... {speed_rows:,} rows", flush=True)
    stats["speed"] = {
        "rows_scanned": speed_rows,
        "distinct_camera_ids": len(speed_cams),
        "joinable_to_assets": False,
        "reason": "speed file has no INTERSECTION column; asset file "
                  "has no camera_id; asset file covers red-light "
                  "cameras only",
    }
    print(f"\nSpeed violations: {speed_rows:,} rows, "
          f"{len(speed_cams)} cameras — NOT joinable to assets "
          f"(no shared key; asset file is red-light only)")

    with open(args.json, "w") as f:
        json.dump(stats, f, indent=2)
    print(f"\nWrote {args.json}")
    if problems:
        print(f"WARNINGS: {len(problems)} (see above)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
