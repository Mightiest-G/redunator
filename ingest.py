#!/usr/bin/env python3
"""Redunator Phase 2 — Step 1: ingest Chicago camera datasets.

Downloads the public Chicago Data Portal datasets (no API key needed):

  - spqx-js37  Red Light Camera Violations   (SODA2 resource endpoint)
  - hhkd-xvj4  Speed Camera Violations       (SODA2 resource endpoint)
  - thvf-6diy  Red Light Camera Locations    (SODA2 resource endpoint)

Endpoint (2026-12-03 migration)
--------------------------------
The old bulk CSV export endpoint
(``/api/views/<id>/rows.csv``) was deprecated by Socrata on
2026-10-07 (advertised sunset 2026-12-22) and already returns
HTTP 410 ``feature_deprecated`` as of 2026-12-03 for all three
datasets. The replacement is the SODA2 resource endpoint::

    https://data.cityofchicago.org/resource/<id>.csv?$limit=<n>&$offset=<n>

(no API key; ``$limit`` caps at 50,000 rows per request, so the two
violation datasets need ``$offset`` paging — implemented here).
Pages are fetched in a deterministic order
(``$order=violation_date,camera_id``) and concatenated; the row
count of the finished file is verified against the live
``$select=count(*)`` for the dataset, and the download fails
loudly if they disagree, so a short page or a paging slip cannot
silently ship a truncated file.

SODA2 format differences (vs the old bulk export)
-------------------------------------------------
The SODA2 CSV is written to disk VERBATIM — no reformatting — so
downstream readers must handle the SODA2 format, not the old bulk
format:

  * Headers are lowercase SODA2 field names (``camera_id``,
    ``violation_date``, ``violations``, ``intersection``, ``address``,
    ``latitude``, ``longitude``, ...) instead of the old UPPER-CASE
    headers with spaces (``CAMERA ID``, ``VIOLATION DATE``, ...).
    See ``features.py`` / ``speed_features.py`` /
    ``validate_camera_assets.py`` / ``retrain_monthly.py`` — all of
    them read the lowercase names now.
  * ``violation_date`` is ISO-8601 (``2016-06-29T00:00:00.000``),
    not ``MM/DD/YYYY``. Readers parse it with pandas' default
    datetime parsing (no ``date_format``).
  * ``violations`` and ``camera_id`` still arrive as numbers-as-text
    (``"6.0"``, ``"1153.0"``), exactly as the bulk export served
    them; the existing float -> int camera normalisation in
    ``features.py`` is unchanged.

The two violation datasets are DAILY granularity (one row per camera
per day) — no hour-of-day data exists in these sources. Do not invent
hourly data downstream.

The locations dataset (thvf-6diy) is the camera ASSET file: one row
per red-light camera approach (~300 rows), with the intersection,
first/second/third approach direction, go-live date, and latitude /
longitude. It has NO camera_id column — it joins to the violation
data on the INTERSECTION string (normalized), red-light cameras
only. There is no equivalent asset dataset for speed cameras, so
speed cameras (CHI###) cannot be joined to it. See
``validate_camera_assets.py`` for the join match rate and the
cameras it does / does not cover, and ``data/raw/INGEST_SUMMARY.md``
for the dataset notes.

Raw output:
  data/raw/red_light_violations.csv
  data/raw/speed_violations.csv
  data/raw/red_light_camera_locations.csv
  data/raw/INGEST_SUMMARY.md   (written by validate.py, or by hand after run)

Usage:
  python ingest.py                  # downloads all datasets (retries once each)
  python ingest.py --only camera_assets   # download one dataset by key
"""
import csv
import hashlib
import io
import os
import sys
import time

import requests

# SODA2 resource endpoint. $limit caps at 50,000 rows per request;
# the big violation datasets are fetched with $offset paging in
# download_paged() below. The old bulk export endpoint
# (https://data.cityofchicago.org/api/views/<id>/rows.csv) is dead
# (HTTP 410 since 2026-12-03) and is no longer referenced anywhere.
SODA_BASE = "https://data.cityofchicago.org/resource/{}.csv"
PAGE_SIZE = 50000  # Socrata $limit cap per request
ORDER = "violation_date,camera_id"  # deterministic paging order

DATASETS = {
    "red_light": {
        "id": "spqx-js37",
        "name": "Red Light Camera Violations",
        "path": os.path.join(
            os.path.dirname(os.path.abspath(__file__)),
            "data", "raw", "red_light_violations.csv",
        ),
    },
    "speed": {
        "id": "hhkd-xvj4",
        "name": "Speed Camera Violations",
        "path": os.path.join(
            os.path.dirname(os.path.abspath(__file__)),
            "data", "raw", "speed_violations.csv",
        ),
    },
    # Camera asset coordinates (red-light only, no camera_id — joins
    # on INTERSECTION; see module docstring). Small file (~300 rows),
    # so a single SODA2 request covers it (no paging needed).
    "camera_assets": {
        "id": "thvf-6diy",
        "name": "Red Light Camera Locations",
        "url": "https://data.cityofchicago.org/resource/thvf-6diy.csv"
               "?$limit=50000",
        "path": os.path.join(
            os.path.dirname(os.path.abspath(__file__)),
            "data", "raw", "red_light_camera_locations.csv",
        ),
    },
}

CHUNK = 1024 * 1024  # 1 MB streaming chunks


def soda_count(dataset_id, max_attempts=2):
    """Live row count for a dataset (``$select=count(*)``).

    Best-effort: returns None if the count request fails, in which
    case the caller pages until a short page instead of verifying
    against an expected total.
    """
    url = (SODA_BASE.format(dataset_id).replace(".csv", ".json")
           + "?$select=count(*)")
    last_exc = None
    for attempt in range(1, max_attempts + 1):
        try:
            r = requests.get(url, timeout=60)
            r.raise_for_status()
            return int(r.json()[0]["count"])
        except Exception as exc:  # noqa: BLE001 - retry once, then give up
            last_exc = exc
            print(f"[count {dataset_id}] attempt {attempt} FAILED: {exc}",
                  flush=True)
            if attempt < max_attempts:
                time.sleep(5)
    print(f"[count {dataset_id}] giving up ({last_exc}); paging will "
          f"stop on a short page instead of verifying against a total",
          flush=True)
    return None


def download_paged(key, spec, max_attempts=2):
    """Download a large dataset via SODA2 $offset paging.

    Pages are requested in ``ORDER`` order, ``PAGE_SIZE`` rows each,
    and concatenated into ``spec["path"]``: the header line is kept
    from page 0 only. Each page is a complete set of rows, so byte
    concatenation is safe (the ``location`` column embeds newlines
    inside quotes, but never across a page boundary). The finished
    row count is verified against the live ``count(*)`` when
    available; a mismatch raises instead of shipping a truncated
    file. Returns (bytes, data_rows).
    """
    dataset_id = spec["id"]
    expected = soda_count(dataset_id)
    if expected is not None:
        print(f"[{key}] live count(*) = {expected:,} rows "
              f"({(expected + PAGE_SIZE - 1) // PAGE_SIZE} pages)",
              flush=True)
    os.makedirs(os.path.dirname(spec["path"]), exist_ok=True)
    sha = hashlib.sha256()
    nbytes = 0
    rows = 0
    offset = 0
    first_page = True
    with open(spec["path"], "wb") as f:
        while True:
            url = (f"{SODA_BASE.format(dataset_id)}"
                   f"?$limit={PAGE_SIZE}&$offset={offset}"
                   f"&$order={ORDER}")
            page_rows = None
            last_exc = None
            for attempt in range(1, max_attempts + 1):
                try:
                    print(f"[{key}] offset {offset}: GET {url}", flush=True)
                    with requests.get(url, stream=True, timeout=120) as r:
                        r.raise_for_status()
                        ctype = r.headers.get("Content-Type", "")
                        print(f"[{key}] offset {offset}: HTTP {r.status_code} "
                              f"Content-Type: {ctype}", flush=True)
                        # Stream the page to a temp buffer in memory:
                        # the header line must be stripped from every
                        # page after the first, and a page body must
                        # not be written until the whole page arrived
                        # (a failed page must not corrupt the file).
                        buf = bytearray()
                        for chunk in r.iter_content(chunk_size=CHUNK):
                            if chunk:
                                buf += chunk
                    break
                except Exception as exc:  # noqa: BLE001 - retry once
                    last_exc = exc
                    print(f"[{key}] offset {offset} attempt {attempt} "
                          f"FAILED: {exc}", flush=True)
                    if attempt < max_attempts:
                        time.sleep(10)
            else:
                raise RuntimeError(
                    f"[{key}] page at offset {offset} failed after "
                    f"{max_attempts} attempts: {last_exc}")
            # Split off the header line (first line of the page).
            nl = buf.find(b"\n")
            if nl == -1:
                raise ValueError(
                    f"[{key}] page at offset {offset} has no header line")
            header, body = bytes(buf[:nl + 1]), bytes(buf[nl + 1:])
            if first_page:
                f.write(header)
                sha.update(header)
                nbytes += len(header)
                first_page = False
            # Count data rows in this page body (CSV-aware: the
            # location column embeds newlines inside quotes, so
            # count logical records with the csv module over the
            # whole body — never split on raw newlines).
            page_rows = sum(1 for _ in csv.reader(
                io.StringIO(body.decode("utf-8", errors="replace"))))
            if page_rows == 0:
                break
            f.write(body)
            sha.update(body)
            nbytes += len(body)
            rows += page_rows
            print(f"[{key}] offset {offset}: +{page_rows:,} rows "
                  f"(total {rows:,})", flush=True)
            offset += PAGE_SIZE
            if page_rows < PAGE_SIZE:
                break  # short page: last page
    print(f"[{key}] done: {nbytes:,} bytes sha256={sha.hexdigest()[:16]}... "
          f"rows={rows:,}", flush=True)
    if expected is not None and rows != expected:
        raise RuntimeError(
            f"[{key}] row count mismatch: downloaded {rows:,} rows but "
            f"live count(*) is {expected:,} — paging slipped; file left "
            f"in place for inspection, re-run to retry")
    return nbytes, rows


def download_one(key, spec, max_attempts=2):
    """Download a small dataset with a single SODA2 request.

    Used by ``camera_assets`` (and any future small dataset): the
    per-dataset ``url`` override is the full request URL. Large
    datasets use ``download_paged`` instead.
    """
    url = spec.get("url") or SODA_BASE.format(spec["id"])
    os.makedirs(os.path.dirname(spec["path"]), exist_ok=True)
    last_exc = None
    for attempt in range(1, max_attempts + 1):
        try:
            print(f"[{key}] attempt {attempt}: GET {url}", flush=True)
            with requests.get(url, stream=True, timeout=120) as r:
                r.raise_for_status()
                ctype = r.headers.get("Content-Type", "")
                print(f"[{key}] HTTP {r.status_code} Content-Type: {ctype}", flush=True)
                sha = hashlib.sha256()
                nbytes = 0
                with open(spec["path"], "wb") as f:
                    for chunk in r.iter_content(chunk_size=CHUNK):
                        if chunk:
                            sha.update(chunk)
                            f.write(chunk)
                            nbytes += len(chunk)
                print(f"[{key}] done: {nbytes:,} bytes sha256={sha.hexdigest()[:16]}...",
                      flush=True)
            # sanity: file must look like CSV, not an HTML error page
            with open(spec["path"], "rb") as f:
                head = f.read(512)
            if head.lstrip().lower().startswith(b"<!doctype") or head.lstrip().lower().startswith(b"<html"):
                raise ValueError("downloaded file looks like an HTML error page, not CSV")
            return nbytes
        except Exception as exc:  # noqa: BLE001 - retry once, then surface
            last_exc = exc
            print(f"[{key}] attempt {attempt} FAILED: {exc}", flush=True)
            if attempt < max_attempts:
                time.sleep(10)
    raise RuntimeError(f"[{key}] download failed after {max_attempts} attempts: {last_exc}")


def main(argv=None):
    import argparse
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--only", choices=sorted(DATASETS),
                    help="download only this dataset key "
                         "(default: all)")
    args = ap.parse_args(argv)
    keys = [args.only] if args.only else list(DATASETS)
    for key in keys:
        spec = DATASETS[key]
        # Large datasets (no single-request "url") page through SODA2;
        # small ones (camera_assets) use one request.
        if "url" in spec:
            download_one(key, spec)
        else:
            download_paged(key, spec)
    print("All downloads complete.", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
