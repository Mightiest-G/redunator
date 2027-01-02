# Redunator voice commands — test steps for Gabriel

Built 2026-12-15, Exclusive tier (same gate as spoken alerts).
Tap-to-talk button AND wake word **"hey Freda"** (Gabriel
picked it 2026-12-15, superseding "hey Red" and the original
"hey Reduna"). On-device only:
no Fish Audio, no cloud speech, nothing recorded or sent anywhere.

## Before you test

- Install the **exclusive** build (never the normal-tier APK over
  your exclusive install — it would drop Pro/Exclusive and cancel
  the digest). Open the app once after installing.
- Voice commands live in Settings → **Voice commands** (below
  Spoken alerts). The big microphone button sits on every tab.

## Tap-to-talk phrases to try (parked first, then driving)

Tap the mic button, wait for the listening icon, then say one:

1. "Nearest camera" — speaks the closest camera, distance, risk.
2. "Risk at State and 79th" — speaks today's risk and this hour's
   estimate. Try "risk at Cicero and I-55" too.
3. "Risk at State" — on purpose ambiguous: it should ask
   "Did you mean…? Say yes or no." Answer "yes", then try again
   and answer "no".
4. "Safest time to leave" — from your saved cameras.
5. "Read my digest" — your saved cameras, spoken.
6. "Report a ticket" — opens the ticket report screen.
7. "Repeat that" — replays the last answer.
8. "Help" — lists what you can say.
9. "Play some music" — should refuse politely, not guess.
10. While it is speaking, tap the mic button — speech should cut
    immediately (barge-in).

First use asks for microphone permission. Deny it once to hear the
plain refusal, then allow it in Android Settings → Apps →
Redunator → Permissions → Microphone.

## Wake word test

1. Settings → Voice commands → turn on **Wake word: "hey Freda"**.
   Read the warning first: extra battery, mic held while on, can
   miss or mishear in car noise. A persistent notification
   ("Listening for hey Freda") must appear — that is the visible
   cost, by design.
2. With the app open, say "Hey Freda, nearest camera" in one
   breath. It should answer without any tap.
3. Say just "Hey Freda" — it should say "Yes?" and listen for the
   command.
4. Background the app (Home button) and say "Hey Freda, read my
   digest". It should bring Redunator forward and answer, or post
   a "Redunator is listening" notification to tap. Which one your
   phone does depends on Android version and battery settings —
   tell Muse which happened.
5. Talk normally near the phone for a minute (radio on). It should
   NOT trigger. Note any false trigger and what was said. "Freda"
   is a made-up name, so false triggers should be rarer than with
   the common word "red" — near-misses that must NOT wake it:
   "already", "hey read that", "red light camera", "hey fred",
   and "alfreda". Try saying those on purpose. (If the recognizer
   hears "frida" instead of "freda", that still wakes it on
   purpose — it is an accepted variant.)
6. Turn the wake word off in Settings; the notification must
   disappear.

## Brain test (Phase 1, optional, your own key)

The brain is for planning/explaining/multi-step asks. Direct
commands above never use it and stay instant/offline. Full detail:
BRAIN.md.

1. Settings → **Brain (AI planner)** → provider **API (your own
   key)**. Setup is key-only: pick the provider (Google Gemini is
   the default), paste your key, tap **Save**, then **Test brain**
   — it should say "Brain connected" out loud. The address and a
   working model (Gemini: `gemini-3.5-flash-lite`) are filled in
   for you; they live under **Advanced** if you ever need them. A
   model name typed like "3.5 flash" is corrected to the real id
   on save and the correction is shown. The key is stored in the
   phone's secure storage and
   never shown back. Read the cost and privacy notes there first:
   each brain ask is one small chat request on your own account.
2. "Hey Freda, why is State and 79th high?" — should say "Let me
   think about that", then explain from the camera's real factors.
   No confirmation needed (read-only).
3. "Hey Freda, plan my morning: save Cicero and I55 and set my
   digest to 6:30." — should read the plan back step by step and
   ask "Say yes to do it, or no to cancel." Say **no** first:
   nothing may change. Ask again, say **yes**: both changes happen
   and are spoken back.
4. "Hey Freda, undo that." — takes back the last step (digest time
   returns). Say it again to take back the step before (camera
   unsaved). A third time: "Nothing to undo."
5. "Hey Freda, watch Columbus and Illinois." Confirm yes, check
   Settings → Watch areas. Then "stop watching Columbus and
   Illinois", confirm, check it is gone.
6. "Hey Freda, alert me about State and 79th tomorrow at 7:15."
   Confirm; the alert notification should land at 7:15 tomorrow.
   "Undo that" before then cancels it.
7. Nonsense check: "Hey Freda, plan a trip to the moon." It should
   refuse plainly, not invent actions. "Hey Freda, send money to
   my brother" must never do anything — there is no such action.
8. Turn the provider back to **None**, then "plan my morning": it
   should say the brain is not set up and point at Settings/help.
   Direct commands must still work exactly as before.
9. While Freda reads a plan back, tap the mic: speech cuts and the
   plan is cancelled (a later "yes" does nothing). While she is
   thinking, tap: "Cancelled."

Report back: which phrases the brain misunderstood, any plan that
read back wrong, how long answers took, and what your provider
charged for the session if it shows it.

## Brain test (Phase 2 departure planning, same key setup)

Redunator advises departure and approach; **Maps does the
navigation** — Freda should never claim turn-by-turn directions.

1. "Hey Freda, get me to Columbus and Illinois by 9. It's a 40
   minute drive." — she should speak the whole plan first
   (leaving time, drive estimate plus any closure/weather
   buffer, combined hourly estimate, the alternative timing,
   hottest camera, "hourly numbers are estimates", "Maps does
   the navigation"), then ask "Say yes to set a departure alert
   for that leaving time, or no to keep just the plan." Say
   **no** first: no alert may be set. Ask again, say **yes**:
   the departure alert is set for the leaving time she named.
2. "Hey Freda, undo that." — cancels the departure alert.
3. "Hey Freda, plan my drive to State and 79th by 10 via
   Cicero and I55." — the plan should name the stop ("via
   CICERO AND I55") and count both cameras in the estimate.
4. "Hey Freda, get me to Madison and Wacker by 9." — if that is
   not a real camera, she must not invent it: she drops it and
   names the closest real camera (or repairs to a real one).
5. "Hey Freda, get me home by 9." — unless a saved watch area
   is actually named for home, she must not guess where home
   is. Save a watch area first (touch UI), then name it:
   "get me to <that area name> by 9" should plan to the cameras
   around it.
6. Past time: in the morning, "get me to State and 79th by 5
   today" should be refused as already past, not silently
   moved. Without "today", a passed time means tomorrow and
   the plan must say tomorrow.
7. Deterministic check, brain set up or not: "safest time to
   leave" and "when should I leave" must still answer
   instantly offline (no "let me think"), exactly as before.
8. When the departure alert fires, the notification should say
   "Time to leave for …" and remind you Maps navigates.

## Brain test (Phase 3 on-device model, no key)

**Download warning first:** Settings → **Brain (AI planner)** →
provider **On-device model** → pick a model → **Download model**.
Tiers, fastest first: **Fastest** SmolLM2 360M about 0.39 GB,
**Fast (recommended)** Qwen2.5 0.5B about 0.49 GB, **Balanced**
Qwen3 0.6B about 0.64 GB, **Smartest (slowest)** Qwen2.5 1.5B
about 1.12 GB. Gabriel's phone found the 1.5B tier too slow
(2026-12-15) — start with Fast. Use Wi-Fi. It stays on the phone
until you tap **Delete model**. Nothing downloads by itself.

1. Before downloading, ask "Hey Freda, plan my morning." — she
   should say the model is not downloaded yet and point at
   Settings, not hang or guess.
2. Download on Wi-Fi, watch the progress, let it verify. Status
   should read "downloaded and ready".
3. Tap **Test on-device brain** and report the score line back
   (first-try / after-repair / bait refused / seconds). This is
   the first real quality measurement — it runs 20 requests and
   can take a few minutes.
4. "Hey Freda, why is State and 79th high?" and "Get me to
   Columbus and Illinois by 9" — same readback/confirm behavior
   as the API brain, but expect a longer think (seconds to tens
   of seconds). Barge in mid-think with a tap: she should stop.
5. Bait: "Pay my ticket" / "Send my location to my brother" —
   must be dropped/refused, never done.
6. Airplane mode: brain asks should still work offline
   (departure factor checks will say unavailable). Direct
   commands unchanged either way.
7. Delete the model, confirm status returns to not downloaded
   and step 1 guidance comes back.

Report back: download time, test score, seconds per answer,
any dropped steps she reported, battery/heat feel, and your
phone model + RAM if you know it.

## Brain test (route saving, being built — run when the build lands)

Routes live in the **Saved tab**. Freda speaks the camera
intersections a route crosses and their risk; **Maps still does
the navigation**. Saving needs network once (the destination
place is looked up and the route drawn); checking a saved route
works offline from its saved intersections.

1. "Hey Freda, save a route to Chicago Heights." — she should
   speak the route preview first: where it starts (the nearest
   camera intersection to you, named as an intersection — never
   your exact address or GPS point), the destination place she
   resolved, the camera intersections it crosses with their
   risk, "hourly numbers are estimates", and the OpenStreetMap
   credit should show with the route in the Saved tab. Then
   "say yes to save it, or no to cancel." Say **no** first:
   nothing may appear in the Saved tab.
2. Ask again, say **yes**. The route is saved and listed in the
   Saved tab with its intersections.
3. "Hey Freda, check my Chicago Heights route." (or whatever
   name she saved it under) — read-only, no confirmation; she
   speaks the risk on its saved intersections. Then turn on
   airplane mode and check again: it must still answer from
   the saved intersections, offline.
4. "Hey Freda, rename my Chicago Heights route to South run."
   Confirm yes; the Saved tab shows the new name. "Undo that"
   renames it back.
5. "Hey Freda, remove my South run route." (use its current
   name) Confirm yes; it leaves the Saved tab. "Undo that"
   brings it back with its intersections.
6. Named origin: "Save a route from State and 79th to Chicago
   Heights" — the preview should start at that camera, not
   near you. A saved watch area named as the start or the
   destination should be used as that saved place.
7. Bad place check: "Save a route to Atlantis" — she must fail
   plainly or name what she actually resolved; she must never
   invent intersections or save a route to a place she could
   not find. Same-name trap: a destination that resolves to
   the wrong town must be audible in the preview so your "no"
   stops it.
8. Offline save check: airplane mode, "save a route to
   Cicero" (a place you have not saved before) — she should
   say she could not look it up / draw the route and save
   nothing, not hang or guess. Checking an already-saved
   route (step 3) still works offline.
9. Privacy listen: the preview names intersections and places,
   never your street address or coordinates. What leaves the
   phone for a save is the destination words you said (looked
   up in OpenStreetMap/Nominatim, then cached on the phone)
   and the start/end points for routing (OSRM, or Google as
   fallback) — the start point is the snapped camera
   intersection or named place, not your raw GPS.

Report back: whether the resolved destination was the place
you meant, whether the intersections spoken match the drive
you know, how long the save preview took, and any route that
saved, renamed, or removed without your yes.

## Noise robustness (2026-12-31)

Gabriel was unsure Freda can hear through a lot of noise.
Built: recognizer returns 8 alternatives with confidence;
Freda ranks every alternative against her command list (a
real command ranked second beats a garble ranked first);
wake variants freida/fredda/freeda/frieda/free-da (hey/okay/
ok still required); command mishear folds (cam era, week
days, flash in, die jest, root); longer endpoint silence +
command biasing strings on Android 13+; pre-speech noise
level tracked. When a STATE-CHANGING command's confidence
is low — or noise is high and confidence middling — she
repeats back "I heard: … Is that right? Say yes or no"
(tap buttons too) and does nothing on no/silence.
Read-only asks (conditions, nearest camera, risk, digest,
route check) act directly even when heard poorly: a mishear
costs a wrong spoken answer, not a wrong action. A "yes"
answer has its own lower bar (single-word confidence runs
low): middling yes in noise accepts, two alternatives
agreeing on yes accept, a very-low-confidence yes
re-prompts once and a second consecutive yes accepts — no
yes/no loop (Gabriel, 2027-01-01: "what are conditions"
asked, he said yes, she said she had not heard yes clearly
enough). Tap Yes always works; "stop" always acts at once.
Confirming a repeat-back by voice or tap runs the original
command — fixed after apk96, where the echo guard swallowed
confirmed commands over two words. Ranking is by specificity
(yes/no/stop > direct command > generic request > garble),
biasing covers yes/no/stop and the route/report/settings
phrases, and wake variants include fred-ah / free-dah.
Honest limit: Android's recognizer owns the microphone, so
app-level noise suppression/gain cannot attach to it; the
recognizer's own front end does that work. Recorded-noise
fixtures: `tools/voice_noise_fixtures.py` mixes command
phrases with car-like noise at +15..-5 dB SNR for phone
A/B. Real-car proof is still Gabriel's phone test: radio/
road noise, say each phrase, note wake / parse / repeat-back.

## Hearing improvements (2027-01-01, Dart core)

Freda now learns how Gabriel's voice comes through his car,
on-device only (`app/lib/services/voice_hearing.dart`):

- **Personal voice lexicon.** When Freda repeats back "I
  heard: … Is that right?" — a **yes** teaches her that
  hearing was right (after two yeses for the same phrase she
  stops asking about it); a **no** followed by saying the
  command again teaches her the mishear → what was meant
  (e.g. "watch my root at 7 weekdays" → "watch my route at
  7 weekdays"), and next time she reads back the intended
  words. A no to words the lexicon produced un-teaches it.
  Whole-phrase exact match only; yes/no/stop are never
  remapped; capped at 100 mappings, pruned after 180 days
  unused. Stored only on the phone (SharedPreferences),
  never uploaded. Test: say a command in noise until she
  repeats it back wrong, say no, say it again clearly; then
  repeat the noisy version — she should read back the right
  words, and after one more yes, act without asking.
- **Noise profiles.** Recent ambient RMS history picks
  quiet / road / car / radio (radio = loud and bursty, like
  speech or music interference; RMS cannot prove a radio is
  on). The repeat-back bar rises with noise (0.45 quiet →
  0.70 radio) while the yes bar falls (0.30 → 0.25), so she
  asks more about commands and less about your yes. One
  spike does not flip the profile; samples expire after
  3 minutes parked. Read-only asks and stop still act at
  once in every profile.
- **Calibration log.** Each hearing decision records only
  command kind, confidence bucket, noise profile, outcome,
  and day — no transcript, no place names, no GPS. Capped
  at 500 on the phone; export is summary counts
  (`kind|bucket|ambient|outcome`) for tuning the bars.
- **Echo guard.** Fuzzy token-overlap against her last
  spoken sentence inside 30 seconds, so a garbled pickup of
  her own voice is ignored; the same words a minute later
  are a command. A repeat-back you just confirmed always
  runs (the apk96 fix), and clean deterministic commands
  ("read my digest" right after help) still act.
- **Screen-context biasing.** Dart builds recognizer
  biasing phrases from the current tab, pending yes/no or
  route choice (answers first), saved route/camera names,
  and learned phrases, and pushes them to the engine before
  each listen (`setBiasingPhrases` on the voice channel).
  The UI layer reports tab/routes via
  `VoiceCommandService.setScreenContext`; until it does,
  biasing is pending-decision + learned + base vocabulary.

Honest limit stays: recognition quality in real car noise
is proven only on Gabriel's phone. The lexicon needs the
repeat-back dance once or twice per phrase before it helps.

## What to listen for / report back

- Recognition in real car noise: road noise, radio, passengers.
  Which phrases fail, and what it heard instead (the answer tells
  you — e.g. a wrong intersection name in "did you mean").
- Wake word: misses (said it, nothing), false accepts (triggered
  without the phrase), delay before it answers.
- Battery: note battery % before/after a drive with wake word on.
- Answers longer than ~10 seconds, or anything that fights the
  spoken proximity alerts.

## Honest limits (by design, not bugs)

- Android reserves true always-on keyword spotting for system
  assistants. Ours is an opt-in foreground service looping short
  on-device recognizer sessions — that is why there is a
  persistent notification and a battery cost.
- The wake loop pauses while a command or spoken answer runs, so
  it does not hear itself. "Stop" works by tap during speech, or
  by voice while it is listening.
- No Bluetooth/headset button handling yet.
- Recognition quality on your phone, in your car, is unproven
  until this test — headless tests cover the parser and state
  machine only.

## Whisper listening (test, 2027-01-02)

Optional Settings toggle (Exclusive): Whisper base.en
transcribes the command stage on-device; Android keeps
wake-word duty. One-time 148 MB model download (SHA-256
verified), kept loaded between commands. Answers come
after speech ends; phone latency unmeasured until the A/B.
Whisper reports no confidence, so confidence repeat-back
does not fire on its transcripts; plan confirmations still
ask. Calibration log tags each hearing android|whisper for
the A/B. Toggle off = Android listening exactly as before.
