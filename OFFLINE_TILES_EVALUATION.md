# Offline map tiles — evaluation (2026-12-15)

**Verdict: do not ship an offline tile cache on the current stack.**
**Update 2026-12-18: shipped via the sane path below** — MapLibre
(maplibre_gl) + self-hosted Chicago PMTiles extract on R2, opt-in
61 MB download in Settings, auto-on when offline, Google map remains
the online fallback. See tools/offline-tiles/README.md.
Both tile sources available to the app today prohibit exactly this,
and the current map library has no offline API. The numbers below
show size is NOT the blocker — licensing is. A sane offline map is
possible, but it means switching map libraries (see "Sane path").

## What the app uses today

`google_maps_flutter` ^2.13.1 (app/pubspec.yaml) — Google Maps SDK
for Android under the hood. It exposes no offline-region / tile-cache
API (the consumer Google Maps app's "offline areas" feature is not
available to SDK apps), and the SDK's own internal tile cache is
opaque and not something the app may seed or rely on.

## Licensing

### Google Maps (current)
Google Maps Platform Terms §3.2.3: no scraping — do not "pre-fetch,
index, store, reshare, or rehost Google Maps Content outside the
services" or "bulk download Google Maps tiles"; no caching except as
expressly permitted, and the Service Specific Terms grant no tile
exception (Place IDs are the notable exemption, not tiles).
Sources: https://developers.google.com/maps/documentation/tile/policies
and the Maps Platform Terms it cites. Downloading Google tiles for
offline use would breach the terms the API key is issued under.

### OpenStreetMap standard tiles (the obvious free alternative)
OSMF Tile Usage Policy for tile.openstreetmap.org: bulk downloading
("any pre-emptive fetching of tiles other than those a user is
actively viewing", including pre-seeding areas/zoom levels and
building tile archives) is prohibited, and "Offline use is not
permitted on tile.openstreetmap.org" — a "download city for offline
use" feature is called out by name. The policy's own advice: use
self-hosted tiles or a provider that explicitly allows
offline/prefetching; vector tiles are suggested.
Source: https://operations.osmfoundation.org/policies/tiles/
(OSM *data* is ODbL-free; the donated tile *servers* are not a CDN.)

## Size estimate (bounded Chicago, raster tiles)

Bounding box 41.64–42.02 N, −87.94…−87.52 W (city extent), standard
slippy-map tile counts:

| Zoom | Tiles | @10 KB/tile | @20 KB/tile |
|------|------:|------------:|------------:|
| z10 | 6 | 0.1 MB | 0.1 MB |
| z11 | 16 | 0.2 MB | 0.3 MB |
| z12 | 42 | 0.4 MB | 0.8 MB |
| z13 | 143 | 1.4 MB | 2.8 MB |
| z14 | 500 | 4.9 MB | 9.8 MB |
| z15 | 1,872 | 18.3 MB | 36.6 MB |
| z16 | 7,238 | 70.7 MB | 141.4 MB |
| z17 | 28,611 | 279 MB | 559 MB |

- z10–z15 (city view down to neighbourhood/street-name level):
  2,579 tiles ≈ **25–50 MB**. Perfectly sane on a phone.
- z10–z16 (building-level): 9,817 tiles ≈ **100–200 MB**. Heavy but
  possible as an opt-in download.
- z17+ is where it explodes; not needed for camera-risk context.

So a bounded Chicago cache is small. It is purely the tile source
that blocks it.

## Sane path (if Gabriel wants offline maps)

Switch the map layer to MapLibre (open-source, has real offline
region support) rendering vector tiles we host or a provider
explicitly allows offline — e.g. a Chicago PMTiles extract built
from OSM data (ODbL, attribution required), served from existing
infrastructure or bundled as an opt-in download. Vector extracts for
one city are typically far smaller than the raster numbers above
(tens of MB at most; exact size needs a test extract build to state
honestly). Costs: a map-library migration (markers, circles,
long-press, dark style all re-done), a tile extract build/refresh
step, and losing Google's map data/POIs. That is a deliberate
product decision, not a bolt-on — not done here.

What the app already does offline: camera data + predictions are
cached (CacheService) and the map screen shows cached markers with
an offline banner; only the base-map tiles go blank/grey without a
connection (whatever the Google SDK happens to have cached).
