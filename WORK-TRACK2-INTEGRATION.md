# WORK-TRACK2-INTEGRATION.md — Events feed (Track 2) integration patch

**For the coordinator to apply after merging Track 2.** This file
contains the ONLY edits to `live_adjust.py` needed to wire the
event-exit surge in. Track 2 did not edit `live_adjust.py` directly
(the other worker also needs it). `events.py` is a new standalone
module (stdlib only — no circular-import risk: it imports nothing
from the repo) and is already tested by `test_events_adjust.py`.

**Status of the wiring decision:** the patch below makes
`adjust_current_hour` *compute* the event surge and apply it to the
current hour (daily total unchanged, same renormalisation as the
weather delta). Whether `/live/risk` *ships* it is a separate
product decision — `backend/routers/live.py` today deliberately
discards every live adjustment and serves the unadjusted baseline
(see "Shipping via /live/risk" at the end). No edit to
`backend/routers/live.py` is included here.

**Design decision the coordinator should confirm:** the event surge
applies on BOTH the profile path and the model path. Unlike the
weather delta it cannot double-count anything the baseline already
embedded (the baseline has no event term at all — the model never
saw events as a feature), so the model-path refusal that exists for
weather does not apply to events. If the coordinator disagrees,
restrict the surge block in Edit 3 to the `else` (profile) branch.

---

## Edit 1 — import (top of `live_adjust.py`)

Old text (exact):

```python
from live_signals import (
    CHICAGO_TZ,
    UTC,
    LiveSignal,
    collect_live_signals,
    is_stale,
)
```

New text:

```python
from events import camera_coords, event_surge_detail
from live_signals import (
    CHICAGO_TZ,
    UTC,
    LiveSignal,
    collect_live_signals,
    is_stale,
)
```

## Edit 2 — docstring of `adjust_current_hour`

Old text (exact):

```python
    Never changes the daily total; never uses a stale signal; never
    raises because a provider failed — with no fresh weather signal
    the output is exactly the unadjusted baseline.
    """
```

New text:

```python
    Never changes the daily total; never uses a stale signal; never
    raises because a provider failed — with no fresh weather signal
    the output is exactly the unadjusted baseline.

    Event-exit surge (Track 2): after the weather factor, the
    current hour is also multiplied by the event surge factor from
    `events.event_surge_detail` (1.10 — UNVALIDATED PRIOR, see
    `events.py`) when a big event at Wrigley Field, Soldier Field,
    or the United Center ended within the last 2 hours and this
    camera is within 2 km of the venue. A missing / empty / corrupt
    `data/events.json` means no surge (factor 1.0), never an error.
    The surge applies on both the profile and model paths: the
    baseline has no event term to double-count.
    """
```

## Edit 3 — compute the surge after the weather factor

Old text (exact):

```python
    hourly = apply_hour_adjustment(hourly_unadjusted, current_hour, factor) \
        if adjustment_applied else list(hourly_unadjusted)
```

New text:

```python
    # -- event-exit surge (Track 2) ----------------------------------
    # Independent of the weather delta: a multiplicative prior on the
    # current hour when a big event just ended near this camera.
    # Applies on both paths (see the docstring). Combined with the
    # weather factor multiplicatively and applied once, below, so the
    # daily total is still unchanged.
    event_detail = {"factor": 1.0, "applied": False, "events": []}
    coords = camera_coords(str(camera_id))
    if coords is None:
        notes.append(
            "no coordinates for this camera in the segment map — "
            "event-exit surge cannot be evaluated (factor 1.0).")
    else:
        event_detail = event_surge_detail(
            coords[0], coords[1], target_hour_chicago)
        if event_detail["applied"]:
            factor = float(factor) * float(event_detail["factor"])
            adjustment_applied = True
            notes.append(
                "event-exit surge applied: "
                + ", ".join(
                    f"{e['name']} ({e['venue']}, ended "
                    f"{e['end'][11:16]}, {e['distance_m']:.0f} m)"
                    for e in event_detail["events"])
                + f" — factor {event_detail['factor']} "
                  f"(UNVALIDATED PRIOR, see events.py).")

    hourly = apply_hour_adjustment(hourly_unadjusted, current_hour, factor) \
        if adjustment_applied else list(hourly_unadjusted)
```

## Edit 4 — return-dict fields

Old text (exact):

```python
        "adjustment_applied": bool(adjustment_applied),
        "adjustment_factor": float(factor),
        "live_weather_multiplier": float(live_mult),
```

New text:

```python
        "adjustment_applied": bool(adjustment_applied),
        "adjustment_factor": float(factor),
        "event_surge_factor": float(event_detail["factor"]),
        "event_surge_applied": bool(event_detail["applied"]),
        "events_active": event_detail["events"],
        "live_weather_multiplier": float(live_mult),
```

## Edit 5 — method marker (optional but recommended)

Old text (exact):

```python
        "method": base["method"] + ("+live" if adjustment_applied
                                    else ""),
```

New text:

```python
        "method": base["method"]
        + ("+live" if adjustment_applied else "")
        + ("+event" if event_detail["applied"] else ""),
```

---

## Verification after applying (coordinator)

```sh
cd ~/workspace/redunator
~/workspace/redunator-venv/bin/python test_events_adjust.py
~/workspace/redunator-venv/bin/python smoke_test_live_adjust.py
~/workspace/redunator-venv/bin/python -c "
from datetime import datetime
from zoneinfo import ZoneInfo
from live_adjust import adjust_current_hour
# Bulls vs Cavaliers 2026-12-03 19:00-21:30; camera 1911 is on
# Madison ~600 m from the United Center.
r = adjust_current_hour('1911', '2026-12-03', current_hour=22,
                        method='profile',
                        expected_weather_multiplier=1.0)
assert r['event_surge_applied'] is True, r
assert r['event_surge_factor'] == 1.10, r
assert abs(r['hourly_sum'] - r['daily_prediction']) < 1e-9
print('event surge wired: 22:00 hour',
      round(r['hourly_unadjusted'][22], 3), '->',
      round(r['hourly'][22], 3))
"
```

Note: the check above passes fabricated-free (live) signals, so the
weather factor may also move the hour on a wet day; the assertions
that matter are `event_surge_applied`, `event_surge_factor`, and the
unchanged daily total.

## Deploy-time choice (2026-12-03, deploy + retrain round)

**Correction to the original design:** the first version of this file
said "deploy a fresh copy by running `scripts/fetch_events.py` at
deploy time" with `data/events.json` git-ignored. That cannot work:
the backend image is built by Cloud Build FROM THE GIT REPO
(`cloudbuild.yaml`, `COPY . .`), so a git-ignored file never reaches
the image and the feed would be inert in production (the loader
tolerates a missing file — factor 1.0, no surge, no error). The file
is public event listings only (names, times, SeatGeek URLs — no
secrets), so the fix is to TRACK it: `data/events.json` was removed
from `.gitignore` 2026-12-03 and the committed copy is the
2026-12-03 01:58 fetch (59 events, window to 2027-03-03).

**Weekly refresh:** `.github/workflows/refresh-events.yml` (Sundays
09:00 Chicago). It runs `scripts/fetch_events.py` on the runner
with the SeatGeek client id from the `SEATGEEK_CLIENT_ID` repo
secret — stdlib-only, no install step. The workflow commits
`data/events.json` only when it changed. A failed fetch (e.g.
HTTP 429 quota) writes nothing — the previous schedule is never
clobbered.

**Source switch 2026-12-03:** Ticketmaster → SeatGeek. The
Discovery API is free, but its developer signup requires a company
and rejects personal email addresses, which Gabriel does not have.
SeatGeek's Platform API is the equivalent free feed (personal
signup, client id, same three venues, same output schema), so the
fetcher was rewritten for it; the loader (`events.py`) needed no
changes. The committed `data/events.json` is still the
Ticketmaster-sourced 01:58 fetch and stays valid until the first
SeatGeek refresh replaces it.

**One Gabriel-side step before the refresh actually runs:** a
SeatGeek Platform API client ID (free, platform.seatgeek.com —
personal signup) stored as a repo secret named
`SEATGEEK_CLIENT_ID`. Until then the workflow fails at the fetch
step and the file only refreshes when someone runs the script
locally with the key exported. (The Cloud Build trigger filter
step is DONE: `redunator-model-redeploy` includes
`data/events.json`, verified 2026-12-03, so a refresh commit
redeploys on its own.)

**Live state 2026-12-03 ~15:02:** a fresh local fetch was attempted
and BLOCKED by Ticketmaster HTTP 429 (quota exhausted on the
connector key — the 01:58 seed run worked; something else burned the
quota since). The committed copy is the 01:58 fetch, same window, so
nothing is stale for deploy purposes. Retry after the quota resets
(midnight UTC).

## Shipping via /live/risk (NOT part of this patch)

`backend/routers/live.py` currently builds its response from
`adj["hourly_unadjusted"]` and hard-codes
`"adjustment_applied": False` — the live adjustment does not ship
(backtest: it does not beat baseline). The event surge is a
different claim from the weather delta, but it is still an
UNVALIDATED PRIOR, so it should NOT ride along silently with a
future "ship the live adjustment" flip. Shipping it needs its own
decision + a small `live.py` change: use `adj["hourly"]` when
`adj["event_surge_applied"]`, surface `event_surge_factor` /
`events_active` in the `live_adjustment` block, and add a reason
line naming the event. That change is deliberately left for the
coordinator / Gabriel, not smuggled into this merge.
