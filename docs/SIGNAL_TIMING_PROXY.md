# Signal-timing proxy (honest limits)

True yellow-light duration per intersection is NOT in Chicago open
data. Getting it needs CDOT signal-timing records — a FOIA, like
the hourly-counts FOIA (S159055-111926) already pending. No timing
values are invented anywhere in Redunator.

What open data does give, now snapshotted weekly in
`data/cameras_snapshot.json` (scripts/fetch_cameras.py):

- Camera approach geometry: `first_approach` / `second_approach` /
  `third_approach` (e.g. NB, SB, EB, WB) from Red Light Camera
  Locations (thvf-6diy) and Speed Camera Locations (4i42-qv3h).
- Intersection/address + coordinates + go_live_date.

Proxy use: number/direction of enforced approaches is a partial
stand-in for intersection complexity (more enforced approaches =
more conflict movements), usable as a documented model feature at
next retrain. It is NOT a yellow-duration measure and must not be
presented as one. If CDOT timing data ever arrives via FOIA, it
replaces this proxy as a real feature.
