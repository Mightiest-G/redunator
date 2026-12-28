# Live conditions, camera status, camera reports, hourly prep

Added 2026-12-28. Dynamic-backend context layer on top of the
existing validated serving path. **Nothing here changes risk
serving**: every response carries `adjustment_applied: false`, the
hourly values stay the unadjusted estimates, and the live
adjustment remains DO NOT SHIP until a measured validation win plus
Gabriel's explicit flip approval (see
`GET /live/hourly_validation/prep`).

Code: `live_conditions.py` (root, pure helpers + TomTom client),
`backend/routers/live_conditions.py` (endpoints),
`backend/storage.py` (`camera_reports` table). Tests:
`backend/tests/test_live_conditions.py`.

## GET /live/conditions

Query: `lat`+`lon` together (or neither = Chicago Loop),
`radius_m` 100–20000 (default 2000), `at` ISO-8601 with offset
(default now, max +24 h). `at` drives the calendar sections
(school zone, events, closures); weather/traffic/CTA always
describe fetch time (`generated_at`).

Sections, each with its own source/freshness — a stale feed is
labelled stale, never dressed as live:

| Section | Source | Freshness rule |
|---|---|---|
| `weather` | Open-Meteo current + forecast (existing `live_signals` providers) | current 1 h, forecast 6 h; stale values dropped to null |
| `traffic` | TomTom flowSegmentData + incidentDetails v5, **only when `TOMTOM_API_KEY` is set** | 5 min in-process cache per point; no key → `status: not_configured`, empty lists (unknown, not zero) |
| `traffic.construction` | TomTom incidents with category `road_works`, split out of `traffic.incidents` | same |
| `events` | `data/events.json` (weekly `scripts/fetch_events.py`; sports APIs + Chicago permits — no SeatGeek) | stale after 8 days (missed weekly refresh + grace) |
| `closures` | `data/closures.json` (CDOT permits `pubx-yq2d`, weekly) | stale after 8 days; permit dates, not live lane state |
| `cta_alerts` | existing keyless CTA alerts summary | cached ≤15 min upstream; no `fetched_at` exposed, labelled unknown |
| `school_zone` | CDOT Children's Safety Zone hours × CPS calendar (`features.cps_school_flags`) | calendar logic, see below |
| `cameras_nearby` | `data/cameras_snapshot.json` (portal `thvf-6diy` + `4i42-qv3h`, weekly) | stale after 8 days |
| `camera_reports` | approved user-report aggregates (below) | 7-day window |

TomTom errors are sanitised to HTTP status / exception type and
the key is redacted from any error string — a `requests` exception
can embed the request URL including the key, so it never reaches a
response or log. Partial failure (flow ok, incidents down) is
`status: degraded` with the surviving half served.

### School-zone active hours

CDOT Children's Safety Zone enforcement hours:

- **School zones:** 07:00–19:00 on school days (Mon–Fri), where
  "school day" is the CPS calendar (breaks, holidays,
  non-attendance days excluded — e.g. 2026-12-28 is winter break,
  inactive). 20 mph applies 07:00–16:00 **only when children are
  present**; the posted limit applies otherwise and 16:00–19:00.
- **Park zones:** park hours, typically 06:00–23:00 daily;
  individual parks vary.

Honest limit: the portal camera snapshot does not record whether a
speed camera is a school-zone or park-zone camera, so the answer
is per zone type (`school_zone.active`,
`park_zone.typically_active`) plus nearby speed cameras — it never
asserts a specific camera is enforcing. New cameras also have a
30-day warning period; `recent_go_live` in the camera feed is the
labelled proxy for that.

## GET /live/cameras/status

Camera feed diff from the existing Chicago-portal ingest
(`scripts/fetch_cameras.py`: red-light locations `thvf-6diy`,
speed locations `4i42-qv3h`).

- Serves the held snapshot (`data/cameras_snapshot.json`) plus the
  last recorded changes (`data/camera_changes.json`):
  `counts` (total/red_light/speed/new/removed/moved/changed/
  recent_go_live), `changes` lists (capped at 100 each), and a
  paginated `cameras` page (`camera_type`, `status`, `limit`
  1–1000, `offset`).
- **Auto-update:** when the snapshot is stale (>8 days) or
  `refresh=true`, it re-fetches both portal datasets (reusing the
  ingest script's parser) and diffs in memory — at most once per
  `REDUNATOR_CAMERA_REFRESH_MIN_INTERVAL_S` (default 3600).
  `REDUNATOR_CAMERA_AUTO_REFRESH=0` disables the stale-triggered
  refresh (explicit `refresh=true` still works). A failed refresh
  keeps serving the last snapshot with `refresh.error` set and
  `stale` honest. The endpoint never writes the data files; the
  weekly cron remains the writer, and a fresher on-disk snapshot
  is picked up automatically.
- `changed` (same camera, different name/approaches/go-live/
  recent flag) is computed on refresh; the on-disk changes file
  predates it, so file-sourced responses return `changed: null`
  with a note instead of pretending zero.
- Per-camera `status` is presence-derived (`listed`, `new`,
  `moved`, `removed`, `recent_go_live_warning_proxy`). The portal
  has no operational/flashing status field, so this never claims a
  camera is working — that is what user reports are for.

## User camera reports

`POST /live/cameras/reports`, `GET /live/cameras/reports`
(alias `.../reports/aggregate`).

- Body is allowlist-only: `camera_id`, `report_type`
  (`flashing` | `out` | `new` | `removed`), `observed_at`
  (ISO-8601 with offset, within the last 7 days, not future).
  Any extra field → 400, so identity/location/notes cannot be
  stored even from a buggy client.
- Stored: camera + type + observed time + moderation status.
  **No user/device/IP, and no submission timestamp.** The per-IP
  throttle (`REDUNATOR_CAMERA_REPORTS_PER_HOUR`, default 10) is
  in-memory only, same pattern as ticket feedback.
- Dedupe: same camera + type + observed minute counts once
  (200 `deduped: true` on a repeat).
- Moderation by corroboration: a report starts `pending`; its
  camera+type cell becomes `approved` and is published in the
  aggregate only at **≥3 deduped reports in 7 days**. Pending
  cells are suppressed entirely (only the suppressed-cell count is
  returned). Reads are aggregate-only — no individual report is
  ever returned. Unknown camera ids are accepted (a `new` camera
  is not in the snapshot yet) and flagged `known_camera: false`.
- Honest limit on "distinct": with no identity stored, distinct
  means distinct observed minutes after dedupe, **not** proven
  distinct people. One person reporting in three minutes is
  indistinguishable from three people; the throttle and the
  aggregate-only read bound the damage, and the API response says
  this in `distinct_definition`.

Privacy policy updated in both copies (`docs/privacy-policy.md`,
`docs/privacy.html`, effective 2026-12-28).

## GET /live/hourly_validation/prep

Readiness report over the existing artifacts
(`hourly_validation_live.json` and siblings): holdout, variant
deviances, the live-adjustment DO NOT SHIP verdict, ground-truth
status (hourly labels do not exist yet — portal data is daily,
FOIA hourly counts unanswered), the label schema needed, split /
metrics / candidate signals / guards for a real validation, local
signal counts (ticket feedback, approved camera-report cells), and
next steps. **Report only:** `serving.flip_performed: false`,
`adjustment_applied: false`. A flip requires hourly ground truth
(or an agreed proxy with pre-registered thresholds), a holdout win
on deviance **and** calibration, and Gabriel's explicit approval.

## Auth

All five new paths join `ENFORCED_PATHS`: open while
`REDUNATOR_AUTH_ENFORCEMENT` is off (installed app unaffected),
device-token-required once Gabriel flips it, exactly like
`/live/risk` and `/ticket_feedback`. A presented token is never
stored with a camera report.
