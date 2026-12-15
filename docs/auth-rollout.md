# Redunator auth rollout — how to flip enforcement on

Written 2026-12-15. **Nothing here is flipped yet.** Deploying the
code that added this file changes nothing for the installed app:
enforcement is off until Gabriel sets the flag below.

## What exists today

- The app has no user accounts. Identity is a **device JWT**: the app
  generates a UUID once, mints a 30-day HS256 token at
  `POST /auth/device`, caches it, sends
  `Authorization: Bearer <token>`, and re-mints + retries once on a
  401 (`app/lib/services/auth_service.dart`, `app/lib/api/client.dart`).
  This shipped in the installed v43 build.
- **Identity endpoints always require a token** (since 2026-11-18):
  `/user_report`, `/user_alerts`, `/user_feedback`, `/user_settings`,
  `/subscriptions/verify`. The token's `sub` is the device's user id
  and the ownership key for its alerts/settings.
- **Public data endpoints are open today**: `/predict_risk`,
  `/predict_risk/batch`, `/intersections`, `/violation_trends`,
  `/live/risk` (plus `/ticket_feedback` when that ships). Anyone who
  knows the URL can call them, token or not. That is the gap the
  flag closes.
- `POST /auth/refresh` (added 2026-12-15) exchanges a still-valid
  token for a fresh 30-day one, same response shape as
  `/auth/device`. The app does not need it — its re-mint-on-401 path
  already works — it exists so a future client can renew without
  resending its device id. An expired token cannot refresh (401);
  re-mint at `/auth/device` instead.
- Honest limit: `/auth/device` mints for anyone who presents a UUID.
  A token proves possession of a device id, not a person. Turning
  enforcement on stops anonymous scraping and gives per-device
  accountability; it is not account security and there are no
  passwords to protect.

## The two env vars

| Variable | Meaning |
|---|---|
| `REDUNATOR_JWT_SECRET` | HS256 signing secret, long random value (32+ bytes). Never commit it, never print it. Unset → `/auth/device` and `/auth/refresh` answer 503 (`jwt_secret_not_configured`) and every token check fails closed with 401. **Already set on the live Cloud Run service** (verified 2026-12-15: minting works). |
| `REDUNATOR_AUTH_ENFORCEMENT` | The flip. `1` / `true` / `yes` / `on` (case-insensitive) = public data endpoints require a valid token. Unset or anything else = **off** (today's behaviour). Read at request time; changing it needs a service restart/redeploy to take effect on Cloud Run, but no code change. |

`GET /health` reports both states without exposing the secret:

```json
"auth": {"enforcement_enabled": false, "jwt_configured": true}
```

Never gated, flag on or off: `/health`, `/app/latest` (update
check), `/auth/device`, `/auth/refresh`, `/docs`, `/privacy`. A
device must always be able to mint a token and check for updates.

## Flip-on order (do not reorder)

1. **Ship the app with token support first.** Already true: v43
   mints, caches, attaches, and refreshes on 401. Any future build
   must keep that behaviour. Do not flip the flag while a
   token-less build is the newest one users can get — its map/query
   screens would start failing with 401.
2. **Confirm the secret is set.** `curl <backend>/health` and check
   `"jwt_configured": true`. If it is ever false, set
   `REDUNATOR_JWT_SECRET` first and redeploy; flipping enforcement
   without a secret 401s *everyone*, including the real app
   (fail-closed by design).
3. **Deploy the backend with the flag still off.** Verify
   `/health` shows `"enforcement_enabled": false` and the installed
   app works normally.
4. **Flip the flag.** On Cloud Run, add the env var to the service
   (example — adjust project/service names to the real ones):

   ```bash
   gcloud run services update redunator-api \
     --region us-central1 \
     --update-env-vars REDUNATOR_AUTH_ENFORCEMENT=1
   ```

5. **Verify immediately:**
   - `curl <backend>/health` → `"enforcement_enabled": true`.
   - `curl <backend>/intersections?limit=1` with no token → 401.
   - Open the installed app: map, query, saved, and digest still
     load (the app attaches its cached token; if the cached token
     is stale it re-mints on the first 401 and retries).
6. **Watch the logs** for `auth_enforcement_rejected` events. A
   burst from one client is a scraper being stopped; a burst from
   everywhere means the app build in the wild is not sending
   tokens — roll back (next section) and fix the app first.

## Rollback

Unset the flag and redeploy/restart:

```bash
gcloud run services update redunator-api \
  --region us-central1 \
  --remove-env-vars REDUNATOR_AUTH_ENFORCEMENT
```

Public endpoints reopen instantly; tokens keep working on the
identity endpoints. No data migration either way.

## Secret rotation

Changing `REDUNATOR_JWT_SECRET` invalidates every outstanding token
at once. Devices re-mint on next launch / first 401, so rotation is
safe to do any time; expect a brief burst of `/auth/device` calls.
Rotate if the secret is ever suspected leaked. Generate with e.g.
`python3 -c "import secrets; print(secrets.token_urlsafe(48))"` and
set it only in the host env / secret manager — never in the repo.
