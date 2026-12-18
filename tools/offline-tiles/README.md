# Offline Chicago map pack

Shipped 2026-12-18. `chicago.pmtiles`: Protomaps basemap extract
(OpenStreetMap data, ODbL, attribution in-app), bbox
-87.94,41.64,-87.52,42.02, z0-15, 63,528,618 bytes,
sha256 ed2ce4bb1a96c133ffcd35f685766d5c9d5364d9b6c21282b4cf5a8784bfd00e.
Hosted: https://pub-a669fd60237044f5adcf7d75c30f8eb2.r2.dev/redunator/chicago.pmtiles
(R2 bucket windy-city-dreams-assets, key redunator/chicago.pmtiles).
App pin: app/lib/services/offline_map_service.dart — update
kOfflinePackBytes/kOfflinePackSha256 whenever the pack changes.

Regenerate (go-pmtiles binary from protomaps/go-pmtiles releases):
  pmtiles extract https://build.protomaps.com/<YYYYMMDD>.pmtiles \
    chicago.pmtiles --bbox=-87.94,41.64,-87.52,42.02 --maxzoom=15
  sha256sum chicago.pmtiles; ls -l chicago.pmtiles
Upload: python3 tools/offline-tiles/upload_r2.py
(scoped temp R2 credentials via the Cloudflare connector; multipart).
Verify: curl -sI <public URL> (200, Accept-Ranges: bytes).
The .pmtiles binary itself is gitignored — R2 is its home.
