# Redunator AI brain — Phase 1 (vocabulary/validator/confirm/undo) + Phase 2 (departure planning)

Built 2026-12-15, Exclusive tier (same gate as voice commands and
spoken alerts). Gabriel approved all three phases. Phase 1 is the
safety core; Phase 2 (same day) adds departure/route-approach
planning on top of it. Phase 3 (on-device brain) follows.

## The rule

**The brain proposes, the validator disposes** (Cocoonance planner
philosophy). The brain is an LLM on the user's own provider account
(their key, their bill). It never acts directly and its own wording
is never spoken. It may only propose actions from the fixed
vocabulary below, as JSON. Every proposal is validated
deterministically on the phone before anything executes; invalid
actions are dropped, the brain gets **one** repair re-ask naming the
problems, and whatever is still invalid is reported in the spoken
readback — never silently guessed.

Deterministic voice commands (tap-to-talk, "hey Freda") stay instant
and offline, behavior unchanged. The brain wakes only for
planning/explaining/multi-step requests: explicit forms ("plan…",
"why is…", "watch…", "get me…", "save…", "remind me…", "explain…",
"set my digest…", "stop watching…") plus a fallback when the
deterministic parser cannot handle the speech, with the spoken
handoff "Let me think about that." If no brain is configured, the
driver hears plain setup guidance — never silence. Timeouts fail
plainly: "I could not reach the brain; tap and try a direct
command." Barge-in (tap or wake word) cuts brain speech and cancels
a plan whose readback was cut; a tap while it thinks cancels the
request.

## Vocabulary (single source of truth: `kBrainActionSpecs`)

| Action | Fields | Kind | Effect |
|---|---|---|---|
| `set_digest_time` | `hour` 0–23 req, `minute` 0–59 | consequential | Digest time (daily + Sunday weekly), re-scheduled |
| `save_camera` | `camera` req | consequential | Save a real camera |
| `remove_saved_camera` | `camera` req (must be saved) | consequential | Remove from saved list |
| `set_alert` | `camera`, `hour` req; `minute`, `day` today/tomorrow | consequential | One-off notification alert |
| `watch_area` | `camera` req, `radius_m` 500/1000/2000 | consequential | Watch area centred on that camera |
| `stop_watch` | `area` req (existing watch area) | consequential | Remove a watch area |
| `report_ticket` | — | consequential | Open the existing ticket-report screen |
| `explain_risk` | `camera` req, `hour` opt | read-only | Factor-based explanation (backend reasons) |
| `safest_departure` | `camera` opt (else saved) | read-only | Safest hour, hourly estimates labelled |
| `read_digest` | — | read-only | Spoken digest (existing builder) |
| `nearest_camera` | — | read-only | Computed on-device; position never sent |
| `risk_at` | `camera` req, `hour` opt | read-only | Today's risk / hourly estimate |
| `plan_departure` | `destination` req (real camera or saved watch area), `arrive_by_hour/minute`, `day`, `stops` ≤4 real cameras, `drive_minutes` 5–240 | consequential | Spoken departure plan; confirm sets departure alert |
| `set_departure_alert` | same fields | consequential | Same plan, asked for as an alert directly |

There are **no** spend, send, share-location, or delete-account
verbs, and the validator rejects any action outside this table.
Consequential actions require spoken confirmation ("Say yes to do
it, or no to cancel"); read-only answers are immediate. Plans are
capped at **8 steps**.

## Validator (`brain_action.dart`)

- Action name must be in the vocabulary; fields must be exactly the
  declared fields — invented fields are rejected, not ignored.
- Camera names must resolve to a **real camera** in the actual list:
  exact normalized match, an existing camera id, or a confident
  fuzzy match with a clear margin (the voice parser's thresholds).
  Ambiguous ("STATE") or invented ("MADISON AND WACKER") names drop,
  with the closest real camera named for the repair re-ask.
- Hours 0–23, minutes 0–59, radius ∈ {500, 1000, 2000}, day ∈
  {today, tomorrow}; integral numbers only.
- State checks: `remove_saved_camera` must name a saved camera;
  `stop_watch` must name an existing watch area.
- Steps beyond 8 drop with the limit named.

## Confirm, log, undo (`brain_executor.dart`)

Every executed action is appended to a persisted on-phone log
(SharedPreferences JSON, last 50) with a serializable inverse.
"Freda, undo that" (also tap-to-talk "undo that") is a deterministic
command — instant, offline, works even with no brain configured —
and restores the prior state: digest time back, camera unsaved /
re-saved, alert cancelled, watch area removed / re-added with its
old radius. Repeated "undo that" walks back a plan step by step.
Read-only answers and opening the ticket screen cannot be undone and
say so honestly; undo never silently skips to an older action.
Execution stops at the first failure and reports how many steps
completed.

## Settings (`brain_client.dart`, Settings → Brain)

Provider picker: **None** (default, brain off) / **API** (your own
key) / **On-device model (coming soon)** — disabled placeholder so
the picker shape is stable for a later phase. API presets follow
the Cocoonance list (OpenAI, Gemini, Grok/xAI, DeepSeek, OpenRouter,
Groq, Ollama, LM Studio, Custom); picking one fills the
OpenAI-compatible base URL. Model name is the user's. The key field
is masked, write-only ("A key is saved"), and stored in platform
secure storage (Android Keystore via `flutter_secure_storage`) —
never in SharedPreferences, never logged, sent only to the chosen
base URL. Plain cost note in Settings: each brain request is one
small chat request on the user's own account (plus one repair retry
when the first plan is invalid); Redunator adds nothing.

## Privacy — exactly what leaves the device

Sent to the user's provider when the brain wakes: the spoken request
as text, current local time, digest time, saved-camera names,
watch-area names, and up to 40 candidate camera names (public
intersections overlapping the request, with typical band). One
repair retry re-sends the same plus the invalid-step list. **Never
sent:** GPS coordinates/trails, device ID, ticket reports, audio.
Recognition stays on-device. Full text in `docs/privacy-policy.md`
and `docs/privacy.html`; summary copy in Settings.

## Phase 2 — departure / route-approach planning

"Get me to State and 79th by 9", "plan my drive home via Cicero",
"when do I need to leave…", multi-stop requests. The brain only
proposes the validated fields above — **it never proposes a
departure time** (an invented `depart_at` field drops like any
other invented field). The departure time is computed
deterministically on the phone (`brain_planner.dart`, pure Dart):

- **Destination** must resolve to a real camera or an existing
  saved watch area (a saved place; exact area name wins over a
  camera sharing it, a bare generic word like "home" never
  silently picks an area). Unknown destinations drop with the
  closest real camera and the saved-area list named, for the one
  repair re-ask. **Stops** are real cameras only, in order,
  capped at 4; one bad/duplicate stop drops the step. **Arrive-by**
  is range-checked; explicit "today" in the past drops, no-day
  past means tomorrow and is labelled tomorrow in the plan.
  `drive_minutes` (5–240) is accepted only as the driver's own
  stated figure.
- **Planning math**: candidate departures every 15 minutes, from
  at most 60 minutes before the latest departure that still makes
  the arrive-by (or the next 4 hours when no arrive-by was given).
  Each candidate scores the sum of the drive cameras' hourly
  estimates at their expected pass hours (stops spread across the
  drive, destination at arrival), scaled by the backend's audit
  event/weather multiplier (capped 0.8–1.5). An earlier departure
  is recommended only when it cuts the combined estimate to ≤90%
  of the latest departure's; ties keep the latest. Drive time is
  the driver's stated figure, else a rough on-device distance
  estimate (straight-line ×1.3 at 30 km/h, +10 min/stop; position
  never leaves the phone), else a stated 30-minute assumption.
  Closures near the drive's cameras add 5 buffer minutes each
  (cap 15), wet weather adds 5 — stated in the plan, never hidden.
  Speed cameras / failed predictions use the typical daily average
  spread flat, and the plan says so.
- **Factors** (closures, events, weather) come from the backend
  `/live/risk` audit block, fetched with the **camera's** public
  coordinates — never the driver's GPS. They are audit-only on the
  backend (`adjustment_applied` stays false, serving/model/digest
  untouched); here they only rank departure times, add stated
  buffer, and get named in the plan. A failed factor fetch plans
  from hourly estimates alone and says the check was unavailable.
- **Spoken plan, one breath, before confirmation**: the preview
  is computed at propose time and the readback speaks departure,
  drive estimate + buffer, arrival, combined hourly estimate, the
  alternative timing, the hottest camera and whether passing it an
  hour later helps, factor notes, "hourly numbers are estimates",
  and **"Redunator advises departure and approach; Maps does the
  navigation"** — no turn-by-turn claims anywhere. "Say yes to set
  a departure alert…, or no to keep just the plan." Refusal sets
  nothing (the plan was still heard); confirmation sets the alert
  at the previewed time through the Phase 1 log/undo machinery
  ("undo that" cancels it). Leaving-now-too-late is said plainly,
  with minutes late.
- **Privacy unchanged toward the provider**: names/times only in
  the request; the computed plan is never sent to the brain. The
  only new data flow is the camera-coordinate factor fetch to the
  Redunator backend (documented in the privacy policy + Settings).
- **Parser**: planning forms ("get me to…", "plan my drive…",
  "when do I need to leave…", "arrive by…", "need to leave…",
  "departure alert…") wake the brain; canonical deterministic
  phrases ("safest time to leave", "when should I leave",
  "nearest camera", "risk at…", digest, help, stop, undo) are
  pinned by tests as NOT captured.
- Mock-proven in `test/brain_planner_test.dart` (fixture hourly
  curves + fixture closure/event/weather): valid plan →
  confirm → alert → undo; refusal sets nothing; invalid
  destination/time dropped + one repair; multi-stop cap;
  past-time rejection; sample spoken plans printed by the tests.

## Interface for Phase 3

- Add an action: one `BrainActionSpec` in `kBrainActionSpecs`
  (prompt + validator derive from it), one executor case in
  `BrainExecutor.executeOne` returning spoken text + undo payload,
  tests. No other door exists.
- `BrainHost` is the complete list of effects a plan can have;
  extend it deliberately, never around it.
- `BrainService.propose()` → `BrainProposal` (actions, dropped,
  readback, needsConfirmation); `execute()` / `undoLast()`.
- Provider seam: `BrainTransport` (HTTP) + `BrainConfig` presets;
  an on-device provider slots in behind `BrainProvider.onDevice`
  and the same propose/validate path.
- The action log format (`BrainLogEntry`) is persisted; keep new
  undo ops additive.

## Honest limits (Phases 1–2)

- No free-text brain answers: questions map to read-only actions
  with deterministic spoken answers.
- Phase 2 drive time is a rough estimate (stated / distance /
  assumed), not a routed ETA, and pass times spread stops evenly
  across the drive. It advises departure and approach only;
  Maps navigates. Tomorrow plans reuse today's hourly pattern
  (labelled estimates).
- The brain cannot see the full camera list (candidate names only);
  a camera it cannot name from the candidates or the driver's words
  will be dropped and reported, not guessed.
- One-off alerts are notifications, not spoken alerts; they use the
  proximity channel/sound and exact-alarm permission when granted.
- Live provider behavior is unproven until Gabriel enters his own
  key — Phase 1 is mock-proven end to end in `test/brain_test.dart`
  (fake transport + fake host). No key was sought or used.
- Serving, model, and digest logic are untouched; hourly values stay
  labelled estimates everywhere the brain speaks them.
