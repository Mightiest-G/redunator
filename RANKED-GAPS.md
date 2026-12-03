# Redunator — Missing Pieces, Ranked

**Source:** the Phase 1–6 Master Production Task List, audited against the repo on 2026-12-03 (`~/workspace/redunator/` — every item checked by grep + file read, not from memory). The core loop is done and live: data in, model trained (RF v2, RMSE 3.29), API live on Cloud Run, Android app shipping APKs, background alerts + spoken alerts + digests working.

**How this is ranked:** what makes money, what gets users, what makes the core prediction better — in that order — divided by effort. "Needs Gabriel" means the step cannot be done by Muse alone.

## Build next — money, users, core quality

### 1. Make subscriptions purchasable (Phase 5.3) — unlocks revenue
- **What's missing:** the 4 Play Console products (`redunator_pro_monthly/yearly`, `redunator_exclusive_monthly/yearly`) were never created, and the backend `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON` is not set on Cloud Run. The app code is already wired (Google Play Billing via `in_app_purchase`); on a real phone `isPro`/`isExclusive` stay false until this lands.
- **Why first:** this is the only item that turns the product into money. Everything else on this list is cost until this ships.
- **Effort:** Small (config + verification, no new code). **Needs Gabriel:** Play Console access + the service-account key.
- **Not needed:** RevenueCat or Stripe — the wired path is Play Billing; adding RevenueCat would be redundant churn.

### 2. Get it on Google Play, beta track (Phase 6.3) — unlocks users
- **What's missing:** the app is not on Play at all. Distribution today is sideloaded APKs from GitHub Actions.
- **Why second:** no users without it — and every network feature below (crowdsourcing, gamification, leaderboards) is dead without a user base. This is the gate for all of them.
- **Effort:** Small–Medium (store listing, beta track, review). **Needs Gabriel:** you excluded Play "for now" — this needs your decision to reverse that.
- **Note:** iOS stays out — you decided no, and nothing here reopens it.

### 3. Events feed — Wrigley / Soldier Field / United Center exit surges (Phase 3.2)
- **What's missing:** nothing. No events integration exists anywhere in the repo.
- **Why third:** event exits are exactly when violation spikes happen — this makes the core prediction better on the highest-risk windows. It is the highest-value pure product improvement on the list.
- **Effort:** Medium (schedule source + surge logic + wiring into the risk adjustment). Likely source: the Ticketmaster connector already exists and covers these venues; team schedules are the fallback.
- **Buildable now, code-only.**

### 4. Wire live TomTom traffic multipliers (Phase 3.2)
- **What's missing:** `TomTomFlowProvider` is a placeholder that raises "API key required" until configured. The keys are verified live; the scaffold exists.
- **Why fourth:** small job, real signal — turns a dead provider into a live delay multiplier. The working traffic signal today is historical congestion aggregates + live CTA bus counts.
- **Effort:** Small. **Buildable now, code-only.**

### 5. Hazard-colored route segments (Phase 4.2)
- **What's missing:** routing and route comparison exist (OSRM + Google Directions fallback, with a per-route risk score), but the route is not sliced into green/yellow/red hazard segments.
- **Why fifth:** it makes the risk the app already computes visible while driving — the core feature, shown instead of summarized. Contained app-side change.
- **Effort:** Small–Medium. **Buildable now, code-only.**
- **Not needed:** the named SDKs (Google Maps Navigation SDK / Mapbox Core Navigation). OSRM + Google Directions already do the routing; swapping SDKs buys nothing.

## Worth doing once the base grows

### 6. Camera-coordinates ingest, `thvf-6diy` (Phase 2.1)
- Data completeness for new cameras (the SKIP-AND-LOG path) and map accuracy. The violation datasets carry the rest. Small. Buildable now.

### 7. School calendars in feature engineering (Phase 2.2)
- Holidays, lags, and congestion proxies are already in. School calendars are the one temporal signal missing, and school zones move speed-camera risk. Small. Buildable now.

### 8. Native geofencing / battery (Phase 6.1)
- Today it's 15-minute periodic background checks, which is already battery-conscious. OS region monitoring is the proper version — worth it once people drive with it daily, not before. Medium.

### 9. Redis (Phase 3.3)
- The in-memory TTL cache works. Redis matters when the backend scales past a single instance (Cloud Run min 0 / max 2 today). Do it at scale, not before. Small–Medium.

## Don't build yet — they need users or a win first

### 10. Crowdsourced reporting + validation voting (Phase 4.4)
- Real feature (Waze-style network effects), but it is dead with one user: nobody to report, nobody to validate. Build it **after** Play distribution, never before. Large.

### 11. Gamification — XP, streaks, badges, leaderboards (Phase 5.1)
- Same chicken-and-egg problem. Leaderboards with one player are a joke, and streaks retain nobody when the user base is one. Build it **after** distribution. Medium–Large.

### 12. LSTM / Prophet ensemble + the 80% accuracy benchmark (Phase 2.3)
- XGBoost already lives in the hourly model; Random Forest v2 is the live daily model and wins on RMSE. A new model family only ships if it beats v2 (ship-only-on-a-win) — and the "accuracy" benchmark doesn't fit a regression model anyway. Only on a measured win. Medium.

### 13. Firebase / Supabase Auth + OAuth sign-on (Phase 5.2)
- Device JWT works. OAuth matters when there are many users across devices. Switching auth is risky churn on a working system — do it when multi-device users demand it, not before. Medium.

### 14. Airflow DAGs (Phase 2.1)
- The ETL works as scripts. Airflow is orchestration elegance with no user-facing win. Only if the pipeline grows past what scripts + a scheduler handle. Medium.

## Don't build — no demand signal, or decided against

### 15. Insurance data handoff portal (Phase 5.4)
- Needs insurer partners that don't exist, plus telemetry and privacy review. No partner, no demand signal. Do not build without a partner first.

### 16. Expansion to other cities (Phase 6.2)
- Chicago isn't distributed yet. No city-swap config until Chicago has users. Do not build.

### 17. iOS (Phase 4.1)
- You decided no. Nothing here reopens it.

### 18. Figma design system, retrofitted (Phase 1.2)
- The UI is built and working. A Figma file now is documentation, not product — only worth it if a redesign is planned. Store screenshots come from the app, not Figma.

## The sequencing rule

Network features (crowdsourcing, gamification, leaderboards) need users first; users need Play distribution first; money needs the subscription switch first. That is the order: **subscriptions → Play beta → events feed + TomTom → route segments → everything else.** Building 10 or 11 before 2 is building a multiplayer game with one player.

---
*Ranked 2026-12-03 from the repo audit. Effort labels are rough (Small = a day or less of focused work, Medium = a few days, Large = a week+).*
