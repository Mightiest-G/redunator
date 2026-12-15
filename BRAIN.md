# Redunator AI brain — Phase 1 (action vocabulary + validator + confirm/undo + settings + mock brain)

Built 2026-12-15, Exclusive tier (same gate as voice commands and
spoken alerts). Gabriel approved all three phases; this is Phase 1
only — the safety core Phases 2–3 extend.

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

## Interface for Phases 2–3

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

## Honest limits (Phase 1)

- No free-text brain answers: questions map to read-only actions
  with deterministic spoken answers. Richer explanation is Phase 2+.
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
