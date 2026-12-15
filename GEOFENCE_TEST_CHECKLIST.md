# Geofence test — plain-language checklist for Gabriel

What this proves: when you walk or drive into the area around a saved
camera (or a watch area), your phone itself notices and tells
Redunator to check for an alert right away, instead of waiting for
the regular 15-minute check. This was built but never tested on a
real phone. The whole test takes about 5 minutes, most of it waiting.

You need: the new Redunator build installed, background alerts on,
and location for Redunator set to "Allow all the time" (Android
Settings → Apps → Redunator → Permissions → Location). If location
is not "Allow all the time", the test will tell you — that is a
result too, not a failure of the test.

## The 5-minute test

1. Open Redunator → Settings → scroll to **Geofence test**.
2. Tap **Check status & log**.
   - Good: "Geofencing available. N region(s) registered…"
   - If it says location is not "Allow all the time", fix that in
     Android Settings first, then come back.
   - If it says geofencing is not available on this phone, stop and
     tell Muse — the 15-minute check still covers your alerts.
3. Tap **Clear log** (so anything that appears next is from this test).
4. Tap **Register test geofence here**. This puts an invisible
   150-metre circle around where you are standing. Because you are
   already inside it, your phone should report "entered" within a
   minute or two.
5. Wait about 2 minutes. You can close the app — that is the point.
6. Open Settings → Geofence test → tap **Check status & log**.
   - Good: the trigger log shows a line like
     `2026-12-15 14:03:22 — entered: test:here`.
     That one line proves the whole chain works on your phone:
     registration, the phone noticing, and Redunator hearing it.
   - Nothing after 5 minutes: tell Muse. Possible causes are battery
     saver putting Redunator to sleep (check Android Settings → Apps
     → Redunator → Battery → Unrestricted) or location being set to
     approximate instead of precise.
7. Optional, the real-world version: leave the app closed, walk or
   ride more than about 200 metres away, wait a minute, then come
   back. Check the log again — a second "entered: test:here" line
   means entry detection works while moving, not just standing still.

## Checking your real saved cameras

1. Save a camera near somewhere you go (or check one already saved).
2. Settings → Geofence test → **Check status & log**: the registered
   list should include `saved:` followed by that camera's number.
3. Next time you go there with the app closed, check the log after:
   an `entered: saved:…` line means it fired. If that camera was
   HIGH that day, you should also have gotten the alert notification
   promptly — at most once per camera per day, same as always.

## Things that are expected, not bugs

- Restarting the phone wipes all geofences (Android does this to
  every app). Opening Redunator once re-registers them. Until then,
  the 15-minute check still covers alerts.
- The test geofence (`test:here`) removes itself the next time the
  app syncs your saved cameras. It never sends alerts by itself; it
  only writes to the log.
- An entry can take a minute or two to arrive, especially with
  battery saver on. Prompt, not instant.
- Unsaving a camera removes its geofence. Turning background alerts
  off removes all of them.

## What to report back

Any one of these tells Muse exactly where things stand:
- "Log shows entered: test:here" → geofencing verified on your phone.
- The exact status text from step 2, if it was not "available".
- "Registered, waited 5 minutes, log still empty" (plus whether
  battery is set to Unrestricted for Redunator).
