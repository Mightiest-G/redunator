# Redunator — Blended Hourly Estimate (four sources)

Built 2026-12-15 (Gabriel approved). FOIA S159055-111926 (true hourly
per-camera counts, Jan 2023–Nov 2026) is unanswered since 2026-11-19.
This improves the hourly **estimate**; it does not replace FOIA labels
and is not a verified win — no hourly ground truth exists to verify
against. Hourly output stays labelled `estimate: true`.

**Serving unchanged:** exposed as `method="blend"` in
`hourly_risk.predict_hourly` / `/predict_risk`, opt-in only. Default
path, model version and `adjustment_applied: false` untouched.
Flipping the default to blend is Gabriel's call, like the serving flip.

## Sources and weights (`hourly_blend.WEIGHTS`)

| Source | Weight | What it is | Weakness |
|---|---|---|---|
| CDOT report | 0.45 | 2024 Automated Enforcement annual report p.11, red-light tickets by time of day, citywide. Only source measuring real tickets → heaviest. | Citywide only; chart digitized (no data labels); 2024 shape |
| Traffic | 0.30 | Traffic Tracker segment slowness share per camera, weekday/weekend. Per-corridor variation. | Feed dead 2026-04-30 (historical shape); slowness varies modestly, so effective influence < nominal |
| Crash | 0.15 | Crashes within 200 m per camera, Dirichlet K=30 toward citywide. Location-specific. | Noisy/sparse; 279 of 730 camera-day-types thin (n<50 after weekday/weekend split), smoothing carries them |
| Rideshare | 0.10 | TNP pickups by community area, weekday/weekend. Neighborhood rhythm. | Skews nightlife/downtown |

Missing local signals fall back to the citywide shape for that source
(traffic 10, rideshare 8 of 730 camera-day-types; logged in artifact
flags). Unknown cameras get the citywide blended shape. Weights in
code renormalize proportionally if a source is absent entirely.

CDOT extraction: `data/hourly/cdot_report_2024.json` — bar heights
digitized from a 200-dpi render (chicago.gov blocks direct fetch;
archive.org snapshot used). Cross-check: digitized total ≈518k vs
report p.8 stated 520,523 tickets (within 0.5%). 2025 report not yet
published (program page lists 2014–2024). Day-of-week chart (p.10)
recorded for validation only — daily model already carries DOW level;
applying it again would double-count. Report has no hour×DOW cross-tab,
so the report shape is the same weekday/weekend; other sources carry
the day-type variation.

## Exact-sum constraint

Weights sum to 1 per camera/day-type (max error 3.3e-16), residual
reconciled on the peak hour. Test: 500 sampled real camera-days,
hourly estimates sum to the real daily violation count (spqx-js37 via
feature table) with error exactly 0.0. `scripts/test_hourly_blend.py`
15/15; backend suite 136/136.

## Validation (honest — stability, not accuracy)

Citywide shape correlations: report vs crash-weekday 0.95, report vs
traffic 0.90, report vs rideshare-weekday 0.82, report vs
rideshare-weekend 0.54 (weekend nightlife diverges, expected).
Blended citywide weekday peaks 15:00–16:00 (6.8% each), trough 04:00
(1.4%); weekend peak 15:00 (6.1%), later evening shoulder.

Old profile (crash+congestion) vs new blend, weekday: mean L1 distance
0.21, peak hour changes for 158 of 365 cameras — the report's real
ticket shape (peak 15:00, fatter overnight than crash shape) moves
things materially. Biggest movers in `data/hourly/blend_validation.json`.

Sample weekday curves (share of day): State & 79th peak 16:00 (7.1%),
Cicero & I-55 peak 15:00 (7.0%, fatter overnight — expressway camera),
Columbus & Illinois peak 17:00 (7.9%). All match old-profile peaks.

## Limits / FOIA path

Weights are reasoned, not fitted (nothing to fit to). Traffic shape is
pre-May-2026. Report shape is 2024 citywide. When FOIA hourly data
lands: it becomes training labels, this blend is the baseline to beat,
and weights can finally be fitted/validated instead of argued.
Rebuild: `scripts/build_hourly_blend.py` (no network; inputs are the
processed artifacts + CDOT JSON).
