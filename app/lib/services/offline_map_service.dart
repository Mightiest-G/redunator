// Offline Chicago map pack: a self-hosted PMTiles extract of the
// Protomaps basemap (OpenStreetMap data, ODbL) rendered with MapLibre.
// This is the "sane path" from OFFLINE_TILES_EVALUATION.md — Google
// and OSM-standard tiles both prohibit offline caching, so the pack
// is our own extract on our own storage, downloaded only when the
// user taps Download in Settings. The online Google map is unchanged
// and remains the fallback whenever no pack is present.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../api/models.dart';
import 'area_watch_service.dart';
import 'risk.dart';

/// Chicago pack (bbox -87.94,41.64,-87.52,42.02, z0-15) cut from the
/// Protomaps daily build 20261217; see tools/offline-tiles/README.md
/// for the regeneration + upload steps. Size/sha are pinned so a
/// truncated or swapped download is rejected, never rendered.
const String kOfflinePackUrl =
    'https://pub-a669fd60237044f5adcf7d75c30f8eb2.r2.dev/redunator/chicago.pmtiles';
const int kOfflinePackBytes = 63528618;
const String kOfflinePackSha256 =
    'ed2ce4bb1a96c133ffcd35f685766d5c9d5364d9b6c21282b4cf5a8784bfd00e';
const String kOfflinePackLabel = 'Chicago offline map (61 MB)';

bool offlinePackMatchesPin(int bytes, String sha256Hex) =>
    bytes == kOfflinePackBytes && sha256Hex == kOfflinePackSha256;

class OfflineMapService {
  OfflineMapService({http.Client? client}) : _client = client ?? http.Client();
  final http.Client _client;

  Future<File> packFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/chicago.pmtiles');
  }

  /// Present only when the file on disk matches the pinned size.
  /// (Full sha is verified at download time; re-hashing 61 MB on
  /// every map open would stall the screen.)
  Future<bool> isDownloaded() async {
    final f = await packFile();
    return await f.exists() && await f.length() == kOfflinePackBytes;
  }

  Future<void> delete() async {
    final f = await packFile();
    if (await f.exists()) await f.delete();
  }

  /// Streams the pack to a temp file, verifies size + sha256, then
  /// renames into place. Any failure deletes the temp file and throws
  /// a plain-language message; a partial pack is never kept.
  Future<void> download({void Function(double fraction)? onProgress}) async {
    final target = await packFile();
    final tmp = File('${target.path}.part');
    try {
      final req = http.Request('GET', Uri.parse(kOfflinePackUrl));
      final resp = await _client.send(req);
      if (resp.statusCode != 200) {
        throw Exception('Download failed (HTTP ${resp.statusCode}).');
      }
      final sink = tmp.openWrite();
      var received = 0;
      await for (final chunk in resp.stream) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received / kOfflinePackBytes);
      }
      await sink.close();
      final digest = await sha256.bind(tmp.openRead()).first;
      if (!offlinePackMatchesPin(received, digest.toString())) {
        throw Exception(
          'Download did not verify (size/checksum mismatch) — '
          'nothing was kept. Try again on a stable connection.',
        );
      }
      await tmp.rename(target.path);
    } catch (_) {
      if (await tmp.exists()) await tmp.delete();
      rethrow;
    }
  }
}

/// Nearest camera to a tapped point, within [maxMeters]; null when the
/// tap was not near any camera. Used for offline-map tap-to-detail
/// (MapLibre circle layers carry no per-feature tap callback here).
Intersection? nearestCamera(
  List<Intersection> cameras,
  double lat,
  double lng, {
  double maxMeters = 400,
}) {
  Intersection? best;
  var bestM = maxMeters;
  for (final cam in cameras) {
    if (cam.latitude == null || cam.longitude == null) continue;
    final d = _haversineM(lat, lng, cam.latitude!, cam.longitude!);
    if (d < bestM) {
      bestM = d;
      best = cam;
    }
  }
  return best;
}

double _haversineM(double lat1, double lng1, double lat2, double lng2) {
  const r = 6371000.0;
  final dLat = (lat2 - lat1) * math.pi / 180;
  final dLng = (lng2 - lng1) * math.pi / 180;
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(lat1 * math.pi / 180) *
          math.cos(lat2 * math.pi / 180) *
          math.sin(dLng / 2) *
          math.sin(dLng / 2);
  return 2 * r * math.asin(math.sqrt(a));
}

String _hexColor(double score) {
  final c = markerColorForScore(score);
  return '#${c.toARGB32().toRadixString(16).padLeft(8, '0').substring(2)}';
}

/// MapLibre style JSON rendering the local PMTiles pack plus camera
/// risk circles and watch-area outlines. No glyphs/sprites: the style
/// deliberately has no text layers, so nothing else needs downloading
/// and the map is fully offline. Street names are the trade-off;
/// camera detail sheets carry the names that matter.
String offlineStyleJson({
  required String packPath,
  required List<Intersection> cameras,
  required Map<String, Prediction> predictions,
  required List<WatchArea> watchAreas,
  required bool dark,
}) {
  final features = <Map<String, dynamic>>[
    for (final cam in cameras)
      if (cam.latitude != null && cam.longitude != null)
        {
          'type': 'Feature',
          'properties': {
            'color': _hexColor(
              predictions[cam.cameraId]?.riskScore ??
                  cam.typicalWeekdayScore,
            ),
            'alpha': cam.isSpeed ? 0.65 : 1.0,
          },
          'geometry': {
            'type': 'Point',
            'coordinates': [cam.longitude, cam.latitude],
          },
        },
  ];
  final watchFeatures = <Map<String, dynamic>>[
    for (final a in watchAreas)
      {
        'type': 'Feature',
        'properties': <String, dynamic>{},
        'geometry': {
          'type': 'Polygon',
          'coordinates': [_circlePolygon(a.latitude, a.longitude, a.radiusM)],
        },
      },
  ];
  Map<String, dynamic> layer(
    String id,
    String type,
    String sourceLayer,
    Map<String, dynamic> paint, {
    List<dynamic>? filter,
    double? minzoom,
  }) =>
      {
        'id': id,
        'type': type,
        'source': 'basemap',
        'source-layer': sourceLayer,
        if (filter != null) 'filter': filter,
        if (minzoom != null) 'minzoom': minzoom,
        'paint': paint,
      };
  final style = <String, dynamic>{
    'version': 8,
    'name': 'Redunator offline Chicago',
    'sources': {
      'basemap': {
        'type': 'vector',
        'url': 'pmtiles://file://$packPath',
        'attribution':
            '© <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors',
      },
      'cameras': {
        'type': 'geojson',
        'data': {'type': 'FeatureCollection', 'features': features},
      },
      'watch': {
        'type': 'geojson',
        'data': {'type': 'FeatureCollection', 'features': watchFeatures},
      },
    },
    'layers': [
      {
        'id': 'background',
        'type': 'background',
        'paint': {'background-color': dark ? '#101418' : '#eef1ea'},
      },
      layer('earth', 'fill', 'earth', {
        'fill-color': dark ? '#1a2027' : '#f2f0e9',
      }),
      layer('landuse', 'fill', 'landuse', {
        'fill-color': dark ? '#1e2a22' : '#dde8d5',
        'fill-opacity': 0.7,
      }),
      layer('water', 'fill', 'water', {
        'fill-color': dark ? '#14304a' : '#a8c8e8',
      }),
      layer('buildings', 'fill', 'buildings', {
        'fill-color': dark ? '#2a3138' : '#d9d4c8',
      }, minzoom: 13),
      layer('roads-minor', 'line', 'roads', {
        'line-color': dark ? '#3a424c' : '#ffffff',
        'line-width': [
          'interpolate', ['linear'], ['zoom'], 11, 0.5, 15, 3,
        ],
      }),
      layer('roads-major', 'line', 'roads', {
        'line-color': dark ? '#8a6d3b' : '#f7c873',
        'line-width': [
          'interpolate', ['linear'], ['zoom'], 10, 1, 15, 6,
        ],
      }, filter: [
        'in',
        ['get', 'kind'],
        ['literal', ['highway', 'major_road']],
      ]),
      {
        'id': 'watch-areas',
        'type': 'fill',
        'source': 'watch',
        'paint': {'fill-color': '#9c27b0', 'fill-opacity': 0.15},
      },
      {
        'id': 'watch-areas-line',
        'type': 'line',
        'source': 'watch',
        'paint': {'line-color': '#9c27b0', 'line-width': 2},
      },
      {
        'id': 'cameras',
        'type': 'circle',
        'source': 'cameras',
        'paint': {
          'circle-radius': [
            'interpolate', ['linear'], ['zoom'], 10, 4, 15, 9,
          ],
          'circle-color': ['get', 'color'],
          'circle-opacity': ['get', 'alpha'],
          'circle-stroke-color': '#ffffff',
          'circle-stroke-width': 1.5,
        },
      },
    ],
  };
  return jsonEncode(style);
}

List<List<double>> _circlePolygon(double lat, double lng, double radiusM) {
  final points = <List<double>>[];
  final dLat = radiusM / 111320;
  final dLng = radiusM / (111320 * math.cos(lat * math.pi / 180));
  for (var i = 0; i <= 48; i++) {
    final t = i / 48 * 2 * math.pi;
    points.add([lng + dLng * math.cos(t), lat + dLat * math.sin(t)]);
  }
  return points;
}
