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
