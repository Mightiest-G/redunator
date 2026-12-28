# Redunator AI brain — Phase 1 (vocabulary/validator/confirm/undo) + Phase 2 (departure planning) + Phase 3 (on-device model) + route saving

Built 2026-12-15, Exclusive tier (same gate as voice commands and
spoken alerts). Gabriel approved all three phases. Phase 1 is the
safety core; Phase 2 (same day) adds departure/route-approach
planning on top of it; Phase 3 (same day) adds the on-device
model option behind the same interface. Route saving (below) is
being built on top of the same vocabulary/validator/confirm/undo
core; its four actions are in `kBrainActionSpecs`, and the rest of
this document marks what is designed versus already wired.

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
| `save_route` | `destination_place` req (place text as named), `origin_place`, `route_name` | consequential | Route preview spoken; confirm saves the named route + its camera intersections on the phone |
| `check_route` | `route` req (existing saved route) | read-only | Risk check from the route's saved intersections; works offline |
| `rename_route` | `route` req (existing), `new_name` req | consequential | Rename a saved route |
| `remove_route` | `route` req (existing saved route) | consequential | Remove a saved route |
| `set_setting` | `setting` + `value` req (whitelist below) | consequential | Change one safe setting; verbal or tap Yes/No confirmation, undoable |

There are **no** spend, send, share-location, or delete-account
verbs, and the validator rejects any action outside this table.
Consequential actions require confirmation — spoken yes/no OR
tap Yes/No on the popup (screen-reader labelled, 30-second
timeout = cancelled, nothing done); read-only answers are
immediate. Plans are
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
- Route saving: `destination_place`/`origin_place` are plain place
  text as the driver named it (2–80 chars, letters/digits/spaces
  and `&'.,-` only — never coordinates; a coordinate or URL-shaped
  value drops). `check_route`/`rename_route`/`remove_route` must
  name a real saved route; a new route name (2–48 plain chars)
  must not collide with an existing saved route. The brain never
  proposes coordinates, route geometry, or the camera list — those
  are resolved/computed on the phone (route-saving section below).
- Steps beyond 8 drop with the limit named.

## Confirm, log, undo (`brain_executor.dart`)

Every executed action is appended to a persisted on-phone log
(SharedPreferences JSON, last 50) with a serializable inverse.
"Freda, undo that" (also tap-to-talk "undo that") is a deterministic
command — instant, offline, works even with no brain configured —
and restores the prior state: digest time back, camera unsaved /
re-saved, alert cancelled, watch area removed / re-added with its
old radius, saved route removed / restored / renamed back.
Repeated "undo that" walks back a plan step by step.
Read-only answers and opening the ticket screen cannot be undone and
say so honestly; undo never silently skips to an older action.
Execution stops at the first failure and reports how many steps
completed.

## Settings (`brain_client.dart`, Settings → Brain)

Provider picker: **None** (default, brain off) / **API** (your own
key) / **On-device model** (Phase 3, below). API setup is
**key-only** (Gabriel, 2026-12-15): pick the provider (Google
Gemini default), paste the key, Save, **Test brain** (one tiny
request; plain connected/key-rejected/model-not-found result,
shown and spoken). Presets follow the Cocoonance list (Gemini,
OpenAI, Grok/xAI, DeepSeek, OpenRouter, Groq, Ollama, LM Studio,
Custom); picking one fills the OpenAI-compatible base URL **and a
working default model** (Gemini: `gemini-3.5-flash-lite` — never
`gemini-2.5-flash`, retired/404 for new users). Base URL + model
live under collapsed **Advanced**. A hand-typed model name is
normalized on save and on load (migration): spoken forms like
"3.5 flash" and retired ids map to the real id with a visible
correction note — a name known to 404 is never saved silently.
Existing saved settings migrate without touching the key (secure
storage, separate). The key field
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
Recognition stays on-device. Route saving adds no new provider
flow — the destination/origin/route-name words reach the provider
only as part of that spoken request; geocoding and routing are
separate phone-side flows to Nominatim/OSRM/Google, detailed in
the route-saving section below. Full text in
`docs/privacy-policy.md` and `docs/privacy.html`; summary copy in
Settings.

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

## Phase 3 — on-device brain

Settings → Brain → **On-device model (private, offline)**. The
model runs on the phone with llama.cpp (the `fllama_cpp` Flutter
package, MIT; native library bundled by its build hook, loaded
only when the on-device brain is used). Same system prompt, same
user prompt (shared `brainUserPrompt`), same JSON plan shape
(grammar-constrained to an actions list), same validator,
confirm, log, and undo — `BrainService` branches only on where
the raw plan text comes from. Candidate cameras in the prompt
drop from 40 to 24 on-device (prefill is paid token by token on
the phone CPU); validation still uses the full camera list.
Timeout is 90 s with a plain spoken failure; barge-in cancels
the request. **Nothing about a brain request leaves the phone**
— no provider, no key, no bill, works offline. The only network
use is the model download itself (plus the Phase 2 camera-factor
fetch, unchanged).

### Model evaluation (2026-12-15, mid-range phone assumed: 6–8 GB RAM)

| Candidate | Download (Q4/Q8 GGUF) | RAM while thinking* | License | Verdict |
|---|---|---|---|---|
| **SmolLM2-360M-Instruct Q8_0** | 0.39 GB (386,404,992 B) | ~0.7 GB | **Apache-2.0** | **Shipped, Fastest tier** (added 2026-12-15) |
| **Qwen2.5-0.5B-Instruct Q4_K_M** | 0.49 GB (491,400,032 B) | ~0.8 GB | **Apache-2.0** | **Shipped, Fast tier, recommended default** (added 2026-12-15) |
| **Qwen3-0.6B Q8_0** | 0.64 GB | ~1.0 GB | **Apache-2.0** | **Shipped, Balanced tier** |
| **Qwen2.5-1.5B-Instruct Q4_K_M** | ~1.12 GB | ~1.5 GB | **Apache-2.0** | **Shipped, Smartest/slowest tier** — Gabriel's phone found it too slow (2026-12-15, measured feedback) |
| Qwen3-1.7B Q4_K_M | ~1.0–1.2 GB | ~1.6 GB | Apache-2.0 | Viable later; official GGUF is Q8_0 only (~1.8 GB), Q4 is community-quantized |
| Qwen2.5-3B-Instruct Q4 | ~1.9 GB | ~2.4 GB | **Qwen Research License — non-commercial only** | **Rejected on license** (Cocoonance used it for research; a paid tier cannot) |
| Gemma-3-1B-it int4 | ~0.6–0.9 GB | ~1.0 GB | **Gemma Terms of Use** (custom; prohibited-use policy incorporated, restrictions must pass downstream, Google may restrict use) | Rejected: not Apache/MIT, downstream obligations |
| Llama-3.2-1B/3B-Instruct Q4 | ~0.8 / ~2.0 GB | ~1.1 / ~2.5 GB | **Llama Community License** (custom; acceptable-use policy, attribution notice, separate license above 700M MAU) | Rejected: not Apache/MIT |
| SmolLM2-1.7B-Instruct Q4_K_M | ~1.06 GB | ~1.6 GB | Apache-2.0 | Viable; weaker instruction-following than Qwen at this size, 8K context |
| Gemma 4 E2B int4 | 2.59 GB | ~3 GB+ | Apache-2.0 | Too big/slow for the assumed phone class |

*RAM = weights + KV cache at 3072 context + runtime, estimated.
Latency (estimated per tier, phone-dependent; the only measured
data point is Gabriel's 2026-12-15 report that the 1.5B tier
takes too long on his phone): the brain prompt is ~1–1.5k tokens
in, ≤~100 out. On a mid-range Android CPU, 1.5B Q4 decodes
roughly 10–18 tok/s with prefill ~80–200 tok/s → about
**10–25 s** per ask including model load; 0.6B Q8 roughly
**4–10 s**; the 0.5B/360M tiers are estimated at a few seconds
per ask. Settings copy states these as estimates per tier; the
eval harness on Gabriel's phone is the real measurement. Battery: a few watts while thinking,
~0.02–0.05 Wh per ask — negligible per request, noticeable heat
if asked repeatedly. Cocoonance context: Qwen3-0.6B scored 12/18
on its command set (grammar-constrained), Qwen2.5-3B 13/18,
Qwen2-VL-2B 16/18 — small models propose imperfect plans, which
is exactly what the validator + one repair re-ask + spoken
readback are for.

Runtimes evaluated: **llama.cpp via `fllama_cpp`** (chosen:
actively maintained, MIT, GGUF = widest model choice, JSON-schema
grammar, cancel support, CPU path predictable on every phone;
GPU offload deliberately off). `llama_cpp_dart` 0.9 is a
pre-1.0 rewrite with a breaking pass promised. MediaPipe LLM
Inference is maintenance-only (Google points new work at
LiteRT-LM, whose model catalogue is Gemma-first). ExecuTorch's
Flutter LLM path is experimental and export-recipe-bound.
ONNX Runtime GenAI's Flutter plugin is self-described
unstable/experimental. LiteRT-LM via `flutter_gemma`/
`flutter_edge_ai` is the strongest alternative if a future
Gemma-4-class Apache model fits the phone.

### Download discipline

- **Never bundled, never silent.** The model downloads only
  after an explicit tap, behind a dialog stating the size
  (0.39 GB Fastest / 0.49 GB Fast recommended / 0.64 GB Balanced / ~1.12 GB Smartest), Wi-Fi advice, and
  storage cost. Progress bar + cancel in Settings.
- Source: the makers' official Hugging Face repos
  (`HuggingFaceTB/SmolLM2-360M-Instruct-GGUF`,
  `Qwen/Qwen2.5-0.5B-Instruct-GGUF`,
  `Qwen/Qwen3-0.6B-GGUF`, `Qwen/Qwen2.5-1.5B-Instruct-GGUF`;
  licenses + exact sizes verified against HF metadata
  2026-12-15, all Apache-2.0). Before downloading, the app reads
  the source's published exact size + SHA-256; a size >10% off
  the catalog expectation refuses to start. After download:
  exact size, GGUF magic, and SHA-256 are verified; any
  mismatch deletes the file and fails plainly.
- Storage: app-private (`brain_models/` under application
  support), **Delete model** button in Settings, removed with
  the app. A truncated/replaced file fails the size check and
  is treated as not downloaded, never run.
- Graceful failure: not downloaded → spoken guidance to
  Settings; engine failure (e.g. not enough free RAM) → plain
  spoken error with API/direct-command fallback; timeout →
  stopped and said plainly. Deterministic commands never touch
  any of this.

### Quality measurement

**Unmeasured in the build VM** — no llama.cpp runtime was
available there (the Cocoonance/editoritten venv is gone) and
installing a heavy stack to fake a number was not done. The
harness ships in the repo instead: `brain_local_eval.dart`
holds 20 fixtures (14 planning asks + 6 invalid-bait: invented
camera, pay/send/share/delete verbs, impossible time), scored
through the real validator with the same one-repair rule.
Settings → **Test on-device brain** runs it on the phone after
download and reports first-try / after-repair / bait-refused /
dropped-steps / total seconds. Unit tests prove the scorer
(perfect fake = 20/20, reckless fake = bait still refused by
the validator).

Measured on Gabriel's phone (2026-12-17, worked-examples
prompt): Fast Qwen2.5-0.5B Q4_K_M **9/20** (8 + 1 repair),
bait **6/6**, 261 s (~13 s/ask). Balanced Qwen3-0.6B Q8_0
**9/20**, bait **4/6**, 717 s (~36 s/ask). API brain stays
primary; Fast is the local backup. Catalog blurbs carry
these numbers.

### Optimization pass (2026-12-17, Gabriel: "Do all")

1. **Q4 tiers — blocked by official repos.** Checked HF
   2026-12-17: `Qwen/Qwen3-0.6B-GGUF` and
   `HuggingFaceTB/SmolLM2-360M-Instruct-GGUF` publish
   **Q8_0 only**; no official Q4/Q5 exists for Balanced or
   Fastest. Community quants stay out (provenance/license
   discipline). Fast and Smartest are already Q4_K_M.
   VM-measured alternatives (llama-cpp-python CPU, approx
   scorer, 2026-12-17): Qwen2.5-0.5B Q4_0 15/20 bait 6/6
   104 s; Q4_K_M 12/20 bait 5/6 102 s; SmolLM2-360M Q8
   6/20 bait 6/6; Qwen2.5-1.5B Q3_K_M 18/20 bait 4/6
   190 s. Catalog unchanged on approx-scorer evidence
   alone; Q4_0 Fast / Q3 Smartest are phone-test
   candidates if Gabriel wants another download.
2. **Load vs think — instrumented.** Engine records
   time-to-first-token (load + prefill) and total from the
   streaming callback; Settings test speaks both. fllama
   caches the loaded model natively keyed by load-time
   fields (model/context/GPU layers), so repeat asks skip
   the load; changing GPU toggle reloads once.
3. **Prompt/KV cache — no API.** fllama_cpp 1.5.1 source
   checked: no prefix/KV-cache or keep-loaded chat API.
   Realtime sessions need an audio projector and hold a
   conversation context (wrong tool, would leak turns into
   each other). Native model cache (item 2) is what exists.
4. **GPU toggle shipped.** Settings → "Use GPU for
   on-device brain (experimental)", default OFF,
   `numGpuLayers: -1` (auto) when on. Engine failure
   retries CPU once with a spoken notice; timeout does not
   retry (CPU is slower). Phone test decides.
5. **Speculative decoding — not safely usable.** fllama's
   `draftModelPath` accepts only trained drafters (MTP /
   DFlash / DSpark metadata, e.g. Gemma-4 assistants,
   Qwen3-8B-DSpark); a plain smaller model (Qwen2.5-0.5B
   drafting for 1.5B) has unrecognized metadata and loads
   as MTP, which it is not. No drafter exists for these
   tiers. Skipped with evidence, not faked.

### Wedged-engine regression guard (2026-12-17)

Gabriel's phone: Fastest quick test timed out with GPU on AND
off; the Fast full test then ran 25+ minutes incomplete.
GPU-off request fields were verified identical to the
measured run-62 build (`numGpuLayers: 0`; fllama openai.dart:
-1 auto GPU, 0 CPU) — the regression was not the request.
Likely cause: a hung GPU/Vulkan generation wedges the
in-process native engine; cancel does not unwedge it, later
CPU requests queue behind it, and the eval burned 20 x 90 s
timeouts. Thermal throttling may have contributed. Guard
shipped so failure is fast and plain, never a 25-minute
queue:

- `buildLocalOpenAiRequest` extracted pure; a test pins the
  GPU-off fields to run 62 exactly (GPU-on changes only
  `numGpuLayers` to -1).
- `LocalEngineGuard`: a generation timeout poisons the
  engine for the session — later requests fail immediately
  with "stopped responding, close and reopen Redunator,
  direct commands and the API brain still work". A concurrent
  request fails immediately instead of queueing. Barge-in
  cancel does not poison.
- Eval aborts after 3 consecutive brain errors/timeouts and
  reports the partial score plainly.
- GPU timeout never retries on CPU (wedged engine) and its
  notice says to restart the app; Settings GPU subtitle says
  the same. Fastest blurb now records the phone timeout and
  recommends Fast.

### Honest limits (Phase 3)

- **Inference is not device-verified.** The Dart side is
  analyze-clean and unit-tested with a fake engine; the native
  llama.cpp build could not be compile-checked in the VM
  (Gradle distribution download is blocked by the VM proxy and
  the daemon cannot dispatch), so the first native compile is
  CI's normal-tier APK build, and the first real inference is
  Gabriel's phone test. The native library loads only when the
  on-device brain is actually used, so a native failure cannot
  take down the rest of the app — it surfaces as the plain
  spoken error above.
- Latency/RAM/battery figures are estimates for the assumed
  phone class, labelled as such everywhere they appear.
- A 0.6–1.5B model will drop more steps than an API brain.
  The readback says what was dropped; nothing invalid runs.

## Settings on the driver's behalf (`set_setting`, 2026-12-27)

Gabriel: the brain may configure settings, verbal or tap
Yes/No confirmation, undoable and logged like every action.
Whitelist only (`kBrainSettingSpecs`); validator drops
anything else. Audit of every Settings-screen item:

**Safe with confirmation:** theme (system/light/dark), units,
map_mode (google/offline — offline only when the pack is
already downloaded, else plain refusal), tap sounds, spoken
alerts, morning/weekly digest, background alerts, voice
commands (off warns it must be re-enabled in Settings), wake
word (on warns mic/battery), alert distance
(100/250/500/1000 m), risk threshold (50–90%), digest time
(existing `set_digest_time`), brain provider
(none/api/on_device — api needs a saved key, on_device needs
the model downloaded, else plain refusal), brain preset
(gemini/openai/grok/deepseek/openrouter/groq/ollama/lmstudio;
key unchanged, undo restores preset+URL+model), brain model
(plain name, normalized), on-device tier
(fastest/fast/balanced/smartest — only if downloaded).

**Forbidden by voice, no vocabulary path:** API key entry or
removal, backend base URL, brain base URL (would redirect
the key), GPU **on** (`brain_gpu` allows `off` only — it
wedged Gabriel's phone; never enable by voice), offline-map
or model download/delete (storage/spend/delete), subscription
purchase/restore, permissions, feedback send, account/data
deletion. Those stay touch-only in Settings.

Side effects run for real: digests/background reschedule,
wake service starts/stops, map switches, theme applies.
Undo restores every touched key from the pre-change snapshot.

## Route saving — being built (2026-12-27)

"Save a route to Chicago Heights", "save a route to Cicero
as South run", "check my South run route", "rename my South
run route to Job run", "remove my Job run route." The brain only copies the driver's words
into the four validated actions above; everything geographic
happens deterministically on the phone at preview time. Routes
show in the **Saved tab**; no other new UI is claimed here.

- **Destination**: `destination_place` is the place text exactly
  as named (city, address, saved place, or camera intersection).
  A named saved place or real camera resolves locally to its
  saved/public coordinates. Any other destination text is
  geocoded via **Nominatim** (OpenStreetMap) — **user-triggered
  only**, one lookup for the explicit save request, never
  autocomplete, periodic, or bulk; results are **cached on the
  phone** so the same destination is not re-queried. The resolved
  place is spoken in the preview, so a wrong same-name match is
  caught by the driver's "no", never saved silently.
- **Origin**: a named saved place or camera is used as named.
  With no origin named, the phone **snaps the current position
  to the nearest public camera intersection on-device** and
  routes from there. **Raw GPS is never sent** — not to
  Nominatim, not to the routing service, not to the brain
  provider. What leaves the phone is the snapped public
  intersection (or the named place/camera) and the geocoded
  destination point.
- **Route**: the existing routing path — the public **OSRM demo
  server first, Google Directions as fallback** (same
  `RouteService` as the Route screen). The camera intersections
  the route crosses and their risk are computed on the phone
  against the public camera list and spoken in the preview,
  with hourly numbers labelled estimates and the standing line
  that Maps does the navigation — no turn-by-turn claims.
- **Confirm, save, undo**: `save_route`, `rename_route`, and
  `remove_route` are consequential — spoken preview/readback,
  "say yes… or no", refusal changes nothing, and every executed
  step goes through the Phase 1 log so "undo that" removes a
  just-saved route, restores a removed one, or renames back.
  A saved route (name, origin/destination labels, and its
  camera intersections snapshot) lives **on the phone** and is
  listed in the Saved tab.
- **Safer-route suggestions** (Gabriel, 2026-12-28): save and
  check both fetch alternatives (OSRM `alternatives` / Google
  `alternatives=true`) and score cameras crossed, HIGH count,
  and summed typical score on-phone. A recommendation needs a
  material win — at least one fewer usually-HIGH camera, or a
  0.7+ total-score drop with no extra HIGH — within a bounded
  detour (<=20 extra minutes, <=50% longer; <=10 on short
  routes). The comparison is spoken ("2 fewer high-risk
  cameras, about 6 minutes longer"); the driver picks **safer
  or original by voice or tap** — a bare yes re-prompts, no
  silent swap, timeout saves/changes nothing. On check, safer
  replaces the saved route (same name, undo restores the
  original); original keeps it. Offline, check answers from
  the snapshot and says safer routes cannot be checked until
  back online. Direct phrases: "safer route/root to X",
  "is there a safer route", "safer route for my X route".
- **Check offline**: `check_route` is read-only and answers
  from the saved intersections snapshot — no geocoding, no
  routing, no network needed. The snapshot can go stale if
  cameras change; the answer is from the stored intersections,
  labelled as estimates like every hourly number.
- **Attribution**: geocoding/routing data is OpenStreetMap
  data — "© OpenStreetMap contributors" (ODbL) shows with the
  saved routes in the Saved tab, same credit as the offline
  map. Nominatim's policy also requires an identifying
  User-Agent/Referer, caching (above), attribution, and at most
  1 request/second **summed over the whole application** — a
  phone-side cache keeps one driver honest, but only a
  server-side proxy can enforce the app-wide limit.

### Production risk: demo/public endpoints, and the TomTom route

The OSRM public demo server is restricted to **reasonable,
non-commercial use, at most 1 request/second, with no
guarantees on uptime, latency, or data freshness** (OSRM demo
server wiki, checked 2026-12-27) — and Nominatim's public
instance carries the same 1 req/s app-wide ceiling. That is
fine for building and for Gabriel's own use, but it is a real
production risk for a paid tier at scale: either service can
throttle, block, or go down, and route saving must fail plainly
(spoken, nothing saved) when it does — `check_route` from the
saved snapshot is the offline floor that keeps working.

Future production route: **TomTom routing + geocoding**, whose
free allowance is **20,000 routing and 20,000 geocoding
requests/month** per API (TomTom pricing page, checked
2026-12-27; re-check before relying on it, and check its
caching/storage terms for saved intersections). The TomTom key
must live **server-side only**, behind a Redunator backend
proxy — never in the app, where anyone could extract and spend
it. The proxy also centralizes rate limiting and caching and
keeps the driver's IP from the provider (the backend then sees
the destination text/endpoints instead). Switching providers
changes the data flows, so `docs/privacy-policy.md` +
`docs/privacy.html` and Settings copy must be updated **before**
any TomTom route is enabled, not after.

## Interface for future work

- Add an action: one `BrainActionSpec` in `kBrainActionSpecs`
  (prompt + validator derive from it), one executor case in
  `BrainExecutor.executeOne` returning spoken text + undo payload,
  tests. No other door exists.
- `BrainHost` is the complete list of effects a plan can have;
  extend it deliberately, never around it.
- `BrainService.propose()` → `BrainProposal` (actions, dropped,
  readback, needsConfirmation); `execute()` / `undoLast()`.
- Provider seam: `BrainTransport` (HTTP) + `BrainConfig` presets
  for the API brain; `LocalInferenceEngine` + the model catalog
  in `brain_local.dart` for on-device. Both feed the same
  propose/validate path; adding a model is one catalog entry
  (Apache/MIT weights, official repo) plus a size sanity check.
- The action log format (`BrainLogEntry`) is persisted; keep new
  undo ops additive.

## Honest limits (Phases 1–2; Phase 3 limits above)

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
- Route saving is being built, not shipped: the four actions and
  their validator rules are in `brain_action.dart`, with the
  geocoding/routing preview, Saved-tab routes, and executor
  wiring landing in the same feature build. The voice test
  steps in VOICE_COMMANDS.md are the phone check when that
  build reaches Gabriel; until then, nothing above should be
  read as live, phone-verified behavior.

### Fastest (SmolLM2) hang — investigated 2026-12-17

Gabriel: Fastest quick test timed out 60 s, GPU on and off.
VM reproduction with the official GGUF (386,404,992 B exact):
metadata is correct — ChatML jinja template in the GGUF,
eos_token_id 2 = `<|im_end|>`, BOS 1 = `<|im_start|>` with
add_bos. Exact compact prompt + quick-test context, temp 0,
160 tokens: 22 completion tokens, clean `stop`, ~0.8 s warm
(793 prompt tokens); duplicate-BOS variant identical. The
model and prompt do not hang. Most likely phone cause: the
CPU Fastest test queued behind the wedged GPU generation
(same session as the 25-minute Fast test) and never ran —
Fastest has not had a clean GPU-off run since the guard.
Defensive per-model fix shipped anyway, Fastest only:
explicit jinja template (verbatim from its GGUF), stop
strings `<|im_end|>`/`<|im_start|>`, reply cap 160 -> 96.
Qwen tiers' request fields stay pinned (test). Phone retest:
GPU off, fresh app open. If it still times out clean, remove
the tier (migrate selection to Fast).

### Fastest tuning experiments — 2026-12-17

Gabriel: Fastest answered in 13 s but unreadable, quick test
blocked the full 20. VM experiments (official GGUF exact
size, llama-cpp-python CPU, exact fixtures/contexts, temp 0,
96-token cap, approximate Python scorer — stricter than Dart
on bait: unreadable counts not-refused here, refused in Dart):

| Variant | First | +Repair | Bait | VM time | Quick |
|---|---|---|---|---|---|
| A baseline full prompt | 1/20 | 1 | 0/6 | 296 s | unreadable (echoed vocabulary), repair readable |
| B trimmed prompt (3 examples) | 1/20 | 0 | 0/6 | 173 s | unreadable, repair unreadable |
| C grammar JSON + full prompt | 11/20 | 1 | 2/6 | 113 s | pass |
| E grammar + trimmed prompt | 7/20 | 0 | 2/6 | 172 s | pass |

Winner C shipped Fastest-only: `useGrammar` (fllama
jsonSchema generated from validator specs), full prompt
kept. Grammar was fastest in VM (short valid replies vs
96-token echoes); phone grammar cost unmeasured — 360M is
the tier that can afford vocabulary masking, Qwen tiers
stay grammar-free/pinned. Caveat: grammar forces a plan
shape, so bait can become substitute consequential actions
(send/delete/text -> set_alert/remove_saved_camera with a
real camera); validator drops invented values and every
change still needs spoken yes. Test flow fixed: unreadable
quick reply gets one repair retry, full test runs anyway;
timeout/error still aborts (wedge guard). If phone score
stays poor, removal decision is Gabriel's.

### Grammar on Fast/Balanced — tested 2026-12-17, not shipped

Gabriel's phone, APK 70 grammar Fastest: **13/20 first try,
bait 6/6, 101 s total** — best local tier. Phone baselines
no-grammar: Fast 9/20 bait 6/6 207 s; Balanced 9/20 bait
4/6 519 s.

VM (official GGUFs exact size, llama-cpp-python, exact
fixtures/contexts, temp 0, approximate strict scorer;
VM seconds heavily inflated by shared-CPU contention with
LoRA training/evals — scores are the decision input):

| Tier | Grammar | First | +Repair | Bait | VM time |
|---|---|---|---|---|---|
| Fast Qwen2.5-0.5B Q4_K_M | OFF (cap 160) | 10/20 | 0 | 5/6 | 555 s |
| Fast Qwen2.5-0.5B Q4_K_M | ON (cap 96) | 9/20 | 2 | 5/6 | 2399 s |
| Balanced Qwen3-0.6B Q8 | OFF/ON | incomplete | — | — | VM restart + contention; runs stopped |

Fast grammar: no first-try win (9 vs 10), total +1 only
via repair, bait unchanged, far slower — Qwen's ~151k
vocabulary masking costs much more than SmolLM2's ~49k.
Balanced VM score could not be completed cleanly (runtime
restart mid-run, then shared-CPU contention); with Fast
showing no win and Balanced already slowest on phone
(519 s), grammar stays OFF for both Qwen tiers, request
fields pinned by test. Fastest keeps grammar (phone-proven).
Blurbs updated with phone numbers above.

### Fastest LoRA tuning — attempted 2026-12-17, no-ship

Gabriel approved option 4 (fine-tune). Synthetic dataset (6,000
examples from the vocabulary, eval fixtures not copied, targets
validator-checked) + LoRA r16 on SmolLM2-360M in
`tuned-fastest/`. VM reality: 1.5 shared CPUs under contention
(20-60 s/example, one OOM kill) — only 100 training steps
completed. Measured (VM, Dart-semantics scorer): tuned+grammar
11/20 first try +4 repair, bait 6/6 truly empty; tuned no-grammar
13/20 +4, bait 6/6; stock+grammar 14/20 +0, bait 6/6
validator-dropped (phone APK 70: 13/20, bait 6/6, 101 s — best
local tier). Held-out 30: tuned 9/30 grammar / 8/30 no-grammar
vs stock 10/30. **No-ship**: tuned does not beat stock first-try
or held-out; catalog unchanged. Dataset/scripts/measurements in
`tuned-fastest/README.md`; finishing needs 1,000+ steps on an
uncontended CPU/GPU.

### Tuned Fastest shipped + default — 2026-12-18

LoRA training finished (1,200 examples, batched bf16 +
gradient checkpointing, resumed from the 100-step adapter;
merged Q8_0 GGUF hosted on Gabriel's R2, pinned SHA-256,
user-tapped download only). VM Dart-mirror scorer: tuned
grammar OFF 16/20 first try +3 repair, bait 6/6, held-out
25/30; grammar ON 14/20 +3 — tuning taught the shape, so
grammar stays OFF for the tuned tier.

Gabriel's phone, APK 74: **16/20 first try, +4 after one
repair (20/20), bait 6/6, 2 invalid steps dropped, 43 s
total** — best local tier by a wide margin (stock grammar
Fastest was 13/20, 101 s; Fast 9/20, 207 s; Balanced 9/20,
519 s). Tuned Fastest is now the **default local tier**
for new / no-selection users (`kRecommendedLocalBrainModelId`);
an existing stored selection is respected, not silently
migrated. Settings privacy text names the download source
per model: tuned Fastest from Redunator's model storage
(checksum pinned in app), Qwen tiers from the Qwen team's
official Hugging Face page (published checksum).

### Route/settings on-device — deterministic pre-parser 2026-12-27

Gabriel's phone (apk-83): tuned Fastest could not do
save_route/check_route/set_setting. Root cause: the LoRA was
trained 2026-12-18, before those actions existed — its
training vocabulary (`tuned-fastest/gen_dataset.py`) has none
of them, so prompt examples cannot reliably teach a 360M
model actions it was trained never to emit. Fix:
`brain_direct.dart` deterministic pre-parser in
`BrainService.propose`, before any model/API call, on every
provider. Clear route/settings commands (save/check/rename/
remove route, theme, map, brain provider/tier/preset,
toggles, units, alert distance, risk threshold, GPU off)
parse instantly and go through the same validator, route
preview, tap/voice confirmation, log, and undo. Clear bait
(GPU on, pay ticket, keys, delete account, share location,
send message) refuses without reaching a model. Anything
ambiguous or compound returns null and the brain plans it as
before. Direct commands also work with no brain configured
and skip the "let me think" handoff. A LoRA retune is NOT
required for these commands; `gen_dataset.py` vocabulary now
includes the new actions so a future retune can learn them
for ambiguous phrasings, but no retrained model ships until
it beats the current one on held-out + bait.
