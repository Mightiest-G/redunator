"""nearest_camera resolves through the shared coordinate loader.

Regression tests for the 2026-12-03 decision: wire
``live_adjust.nearest_camera`` to ``events.all_camera_coords`` so
the 4 manual-coords cameras (1623, 2552, 2592, 2662) are candidates,
and feed the manual coordinates into the segment-map source
(``hourly_ingest.load_cameras``) so step_map fills their rows.

Grounded numbers: the 4 manual coordinates are from
data/camera_coords_manual.csv (WORK-TRACK2-GEOCODE.md); the Loop
anchor (41.8781, -87.6298) resolved to camera 3041 at ~443 m before
and after the change — the 4 new candidates are all far from the
Loop, so existing resolutions must not move.
"""

from __future__ import annotations

import pytest

from events import all_camera_coords
from live_adjust import nearest_camera

MANUAL = {
    "1623": (41.9324, -87.66839),    # Ashland & Diversey
    "2552": (41.68477, -87.64257),   # 115th & Halsted
    "2592": (41.7068, -87.64314),    # Halsted & 103rd
    "2662": (41.75161, -87.57599),   # Jeffery & 79th
}


def test_all_cameras_have_coords():
    assert len(all_camera_coords()) == 365


@pytest.mark.parametrize("cam_id, coords", sorted(MANUAL.items()))
def test_manual_camera_is_nearest_at_its_own_coords(cam_id, coords):
    cam, dist_m = nearest_camera(*coords)
    assert cam == cam_id
    assert dist_m == pytest.approx(0.0, abs=1.0)


def test_point_near_ashland_diversey_resolves_to_1623():
    # ~70 m from 1623's coords; the next nearest camera is kilometres away.
    cam, dist_m = nearest_camera(41.9330, -87.6680)
    assert cam == "1623"
    assert dist_m < 200.0


def test_loop_anchor_unchanged():
    cam, dist_m = nearest_camera(41.8781, -87.6298)
    assert cam == "3041"
    assert dist_m == pytest.approx(442.6, abs=5.0)
