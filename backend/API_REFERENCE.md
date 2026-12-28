# Redunator backend — API reference (2026-12-28)

Backend-owned contract for the Flutter app. The app-side copy is
`app/API_REFERENCE.md` (owned by the app lane — mirror auth changes
there too). Base URL locally is `http://127.0.0.1:8000`; live it is
the Cloud Run URL. OpenAPI docs: `GET /docs`, `GET /openapi.json`
(15 paths). Errors everywhere are `{"error": ..., "message": ...}`
(400 bad request, 401 unauthorized, 404 not found, 422 validation,
429 rate limited, 502 upstream verification failed, 503 not
configured, 500 internal). Rate limit: 100 req/min per client IP
(in-memory, sliding window); `/health`, `/app/latest`, `/docs`,
`/openapi.json`, `/redoc` are exempt.

## Auth — device JWTs (added 2026-11-18)

The app has no user accounts. Identity is a per-device JWT:

1. The app generates a UUID `device_id` once (persist it on the
   device) and mints a token:
2. The app sends `Authorization: Bearer <token>` on every user
   endpoint. The token's `sub` claim IS the user id.
3. Tokens live 30 days; the app re-mints on launch when expired
   (or on a 401).

### POST /auth/device

Request body (JSON): `{"device_id": "<uuid>"}` — any UUID spelling
is accepted and normalised to canonical lowercase form.

Response 200:
```json
{"access_token": "<jwt>", "token_type": "bearer", "expires_in": 2592000}
```

Errors: missing / non-UUID `device_id` → 400 `invalid_parameters`.
When `REDUNATOR_JWT_SECRET` is not set on the server → **503**
```json
{"error": "service_unavailable",
 "message": "Device auth is not configured on this server: REDUNATOR_JWT_SECRET is not set.",
 "reason": "jwt_secret_not_configured"}
```
(same fallback pattern as `GET /app/latest`).

JWT details: HS256, secret `REDUNATOR_JWT_SECRET`, claims
`sub` = device_id, `iss` = `"redunator"`, `iat`, `exp` = +30 days.
Rotating the secret invalidates every outstanding token at once;
devices simply mint a fresh one. There is no server-side token
store. The secret must be a long random value (32+ bytes), never
committed, never printed, never put in a URL.

### POST /auth/refresh (added 2026-12-15)

Header: `Authorization: Bearer <still-valid token>`. Response 200:
same shape as `POST /auth/device` (fresh 30-day token, same `sub`).
Missing / malformed / expired / mis-signed token → 401 (an expired
token cannot refresh — re-mint at `/auth/device`). Secret unset →
503 `jwt_secret_not_configured`, same as `/auth/device`. The app's
re-mint-on-401 path remains the primary refresh mechanism; this
endpoint is for proactive renewal without resending the device id.

### Protected endpoints (401 without a valid token)

All four user endpoints plus subscription verification require the
Bearer token. Missing / malformed / expired / mis-signed / wrong-
issuer token → **401** `{"error": "unauthorized", "message": ...}`.
The old `X-User-Id` header and `user_id` body field are ignored
for identity entirely, and the old `X-Api-Key` gate is gone.

### Public endpoints + the enforcement flag (added 2026-12-15)

`/predict_risk`, `/predict_risk/batch`, `/intersections`,
`/violation_trends`, and `/live/risk` are open **until**
`REDUNATOR_AUTH_ENFORCEMENT` is set truthy (`1`/`true`/`yes`/`on`)
on the server; then they also require a valid Bearer token (401
otherwise, with `WWW-Authenticate: Bearer`). Default is off, so
deploying the flag code changes nothing for the installed app.
`/health` reports `auth.enforcement_enabled` and
`auth.jwt_configured`. Flip order and rollback:
`docs/auth-rollout.md`.

- `POST /user_report` → 201. Body: `camera_id` and/or `lat`+`lon`
  (at least one location form required), optional `timestamp`
  (ISO-8601), optional `note`. Returns the stored report.
- `GET /user_report/{id}` → 200 the stored report. A report owned
  by another device → 404 `not_found` (no existence leak).
- `GET /user_alerts` → 200 `{"user_id", "alerts": [...]}`. Query:
  `active_only` (default true).
- `POST /user_alerts` → 201. Body: `lat`, `lon` (required),
  `radius_m` (default 2000, 100…50000), `threshold` (LOW/MEDIUM/
  HIGH, default MEDIUM), optional `threshold_value` (≥ 0),
  optional `name`.
- `DELETE /user_alerts/{id}` → 200 the deactivated alert
  (`active: false`); unknown id for this device → 404.
- `POST /user_feedback` → 201. Body: `text` (required; `message`
  accepted as an alias), optional `rating` (int 1…5), optional
  `category`.
- `GET /user_settings` → 200 `{"user_id", "settings": {...}}`
  merged over defaults (`units: metric`, `alert_radius_m: 2000`,
  `risk_threshold: MEDIUM`, `notifications: {email: false, push:
  false}`).
- `POST /user_settings` → 200 merged settings. Body: flat object
  or `{"settings": {...}}`; merges over stored values.

### POST /subscriptions/verify

Requires the device JWT. Request body (JSON):
```json
{"product_id": "pro_monthly", "purchase_token": "<from Play Billing>",
 "device_id": "<same device as the token>"}
```
`device_id` must match the token's device (mismatch → 401).

Response 200 when Google Play verification is configured
(service-account JSON at `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON`):
```json
{"valid": true, "product_id": "pro_monthly",
 "expiry": "2026-12-18T06:44:14Z", "auto_renewing": true,
 "reason": null}
```
- `valid` is true for `SUBSCRIPTION_STATE_ACTIVE` and
  `SUBSCRIPTION_STATE_IN_GRACE_PERIOD`, false otherwise
  (cancelled, expired, on hold, paused).
- `expiry` is the matching line item's `expiryTime` (RFC 3339).
- `auto_renewing` is false when the line item has no
  `autoRenewingPlan`, else its `autoRenewEnabled` value.
- A purchase token Google does not know → `valid: false` with
  `reason: "purchase_token_invalid"`.
- A Google-side failure (bad service account, 5xx, network) →
  **502** `{"error": "play_verification_failed", ...}`.

Response 200 when the service account is NOT configured:
```json
{"valid": null, "reason": "play_verification_not_configured"}
```

**Stateless (deliberate, for now):** no entitlement is stored
server-side. The app caches Pro status locally and re-validates
on launch. A later phase can persist verified entitlements keyed
by device_id.

## Public endpoints (no token)

- `GET /health` — liveness + model version + data freshness.
- `GET /app/latest` — latest GitHub release for the in-app update
  check. Without `GITHUB_TOKEN` (or when GitHub is unreachable)
  answers 200 with nulls + `reason`
  (`github_token_not_configured` / `github_lookup_failed`).
- `POST /predict_risk`, `POST /predict_risk/batch`,
  `GET /intersections`, `GET /speed_cameras`, `GET /violation_trends`, `GET /live/risk`
  — unchanged (see `app/API_REFERENCE.md` for their shapes).

### Ticket feedback (added 2026-12-15)

"I got a ticket" reports for model calibration. **Camera +
date/time + type only** — the body is allowlist-validated and any
extra field is a 400, so no personal data can be stored; no
identity is read and the throttle IP is memory-only. Open while
the enforcement flag is off, token-required once it flips (like
the other public endpoints).

- `POST /ticket_feedback` → 201. Body:
  `{"camera_id": "1413", "occurred_at": "2026-12-15T14:30:00-06:00",
  "ticket_type": "red_light" | "speed" | "other"}`.
  `occurred_at` must carry a UTC offset, not be in the future, and
  be within two years. Response: `{id, camera_id, ticket_type,
  occurred_at, known_camera, deduped}`. Same camera+type+occurred
  minute again → 200 with `deduped: true` (counts once). Per-IP
  throttle `REDUNATOR_TICKET_FEEDBACK_PER_HOUR` (default 10) → 429
  with `Retry-After`. Unknown camera ids are accepted but flagged
  `known_camera: false` (new/speed cameras are not all profiled).
- `GET /ticket_feedback/aggregate` → counts only:
  `{total, by_camera: [{camera_id, count}], by_hour: [{hour,
  count}], by_type: [{ticket_type, count}]}`. `by_hour` is the
  local hour as reported. Optional filters `camera_id`,
  `ticket_type`, `since`, `until` (ISO-8601, combine with AND).

### Live conditions / camera status / camera reports (added 2026-12-28)

Audit-only context; nothing changes risk serving and every
response carries `adjustment_applied: false`. Full design:
`docs/live-conditions.md`. All five paths are open while the
enforcement flag is off and token-required once it flips.

- `GET /live/conditions` — bundle near a point: `lat`+`lon`
  together (or neither = Loop), `radius_m` 100–20000 (default
  2000), `at` ISO-8601 with offset (default now, ≤+24 h; drives
  school-zone/events/closures, weather/traffic/CTA describe fetch
  time). Sections: `weather` (Open-Meteo, stale values dropped),
  `traffic` (TomTom flow + incidents + `construction` =
  road_works, only when `TOMTOM_API_KEY` is set, else
  `status: not_configured`), `events`, `closures` (CDOT permits),
  `cta_alerts`, `school_zone` (CDOT hours × CPS calendar +
  nearby speed cameras), `cameras_nearby`, `camera_reports`
  (approved aggregates). Each section carries source/fetched_at/
  stale (weekly files stale after 8 days).
- `GET /live/cameras/status` — portal camera feed diff
  (thvf-6diy + 4i42-qv3h): counts, `changes`
  new/removed/moved/changed, paginated `cameras` with
  presence-derived `status` (`listed`/`new`/`moved`/`removed`/
  `recent_go_live_warning_proxy`; filters `camera_type`, `status`,
  `limit` 1–1000, `offset`). Stale snapshot (>8 days) or
  `refresh=true` re-fetches the portal and diffs in memory, at
  most once per `REDUNATOR_CAMERA_REFRESH_MIN_INTERVAL_S`
  (default 3600); failure keeps the last snapshot, labelled stale
  with `refresh.error`. Never writes the data files.
- `POST /live/cameras/reports` → 201. Body allowlist-only:
  `{"camera_id": "CHI230", "report_type":
  "flashing"|"out"|"new"|"removed", "observed_at":
  "2026-12-28T14:30:00-06:00"}` (offset required, ≤7 days old).
  Extra field → 400. No identity/device/IP/submission-time stored;
  per-IP throttle `REDUNATOR_CAMERA_REPORTS_PER_HOUR` (default
  10, memory-only) → 429. Same camera+type+minute → 200
  `deduped: true`. Response carries `moderation_status`
  (`pending` until the cell reaches 3 deduped reports in 7 days,
  then `approved`), `cell_report_count`, `known_camera`.
- `GET /live/cameras/reports` (alias `.../reports/aggregate`) →
  approved aggregates only: `{threshold: 3, approved:
  [{camera_id, report_type, count, first/last_observed_at_utc,
  moderation_status}], approved_cell_count,
  suppressed_pending_cells, window_hours}`. Filters `camera_id`,
  `report_type`, `window_hours` 1–720 (default 168). Pending
  cells are suppressed entirely; individual reports are never
  returned. "Distinct" = distinct observed minutes after dedupe,
  not proven distinct people (no identity stored).
- `GET /live/hourly_validation/prep` → hourly-validation readiness
  report over the existing artifacts (holdout, variant deviances,
  DO NOT SHIP verdict, ground-truth status, label schema, design,
  next steps). Report only: `serving.flip_performed: false`,
  `adjustment_applied: false`.

## CORS

Default allow-list is empty (deny): the API serves a native app
only, so no browser origin is allowed unless explicitly listed in
`REDUNATOR_CORS_ORIGINS` (comma-separated).

## Storage

SQLite by default (`data/redunator.db`, override
`REDUNATOR_DB_PATH`); PostgreSQL when `DATABASE_URL` is a
`postgresql://` / `postgres://` URL (driver `psycopg[binary]`,
installed). The Postgres code path is verified as far as possible
without a live server (DDL variants, `%s` placeholders,
`RETURNING id`, `ON CONFLICT` upsert — see
`backend/tests/test_postgres_path.py`); **a live Postgres
round-trip has never run** — provision one and set `DATABASE_URL`
before relying on it.

## Environment variables (backend)

| Variable | Default | What it does |
|---|---|---|
| `REDUNATOR_JWT_SECRET` | (unset → auth fails closed) | HS256 secret for device JWTs. Required for the user endpoints. |
| `REDUNATOR_AUTH_ENFORCEMENT` | (unset = off) | Truthy (`1`/`true`/`yes`/`on`) → public data endpoints also require a valid device token. See `docs/auth-rollout.md`. |
| `REDUNATOR_TICKET_FEEDBACK_PER_HOUR` | `10` | Per-IP hourly throttle for `POST /ticket_feedback` (in-memory; IPs never persisted). |
| `REDUNATOR_CAMERA_REPORTS_PER_HOUR` | `10` | Per-IP hourly throttle for `POST /live/cameras/reports` (in-memory; IPs never persisted). |
| `REDUNATOR_CAMERA_REFRESH_MIN_INTERVAL_S` | `3600` | Minimum seconds between portal re-fetches in `GET /live/cameras/status`. |
| `REDUNATOR_CAMERA_AUTO_REFRESH` | `1` | `0` disables the stale-snapshot auto-refresh (explicit `refresh=true` still works). |
| `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON` | (unset → verify returns `valid: null`) | Filesystem path to a Google Play service-account JSON file. |
| `DATABASE_URL` | (unset → SQLite) | `postgresql://…` switches the user store to Postgres. |
| `REDUNATOR_DB_PATH` | `<root>/data/redunator.db` | SQLite file for the user store. |
| `REDUNATOR_CORS_ORIGINS` | (empty = deny) | Comma-separated allowed origins. |
| `REDUNATOR_RATE_LIMIT_PER_MIN` | `100` | Requests/minute per client IP. |
| `REDUNATOR_HOST` / `REDUNATOR_PORT` | `127.0.0.1` / `8000` | Bind host/port. |
| `REDUNATOR_MAX_NEAREST_M` | `2000` | Max distance for lat/lon → nearest camera. |
| `GITHUB_TOKEN` | (unset) | Read-only GitHub token for `GET /app/latest`. |
| `TOMTOM_API_KEY` / `HERE_API_KEY` / `CTA_BUS_API_KEY` | (unset) | Key-gated live providers for `/live/risk`; `TOMTOM_API_KEY` also gates traffic/incidents/construction in `/live/conditions`. |
