// Routing for the Route screen.
//
// PRIMARY SOURCE: OSRM (Open Source Routing Machine) public demo
// server — https://router.project-osrm.org — free, no API key, no
// account. Chosen because it needs nothing from Gabriel and works
// out of the box; the route geometry comes back as GeoJSON.
// Rate limits on the public demo server are modest (it is a demo);
// if it ever becomes unreliable, the Google fallback below takes over.
//
// FALLBACK: Google Maps Directions API, using the SAME Google Maps
// API key as the map (lib/config.dart). It is only used when OSRM
// fails AND a key is configured. To enable it Gabriel only needs the
// "Directions API" enabled on the same key in Google Cloud console —
// no second key, no extra account.
// If both fail, the screen shows the exact error and the OSRM URL so
// Gabriel can check it in a browser.
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import 'models.dart';

class LatLngPoint {
  const LatLngPoint(this.latitude, this.longitude);
  final double latitude;
  final double longitude;

  Map<String, dynamic> toJson() => {'lat': latitude, 'lng': longitude};
}

class RouteResult {
  RouteResult({
    required this.points,
    required this.distanceM,
    required this.durationS,
    required this.source,
    this.label = '',
  });
  final List<LatLngPoint> points;
  final double distanceM;
  final double durationS;
  final String source; // 'OSRM' or 'Google Directions'

  /// Display label for route comparison ('Fastest', 'Alternative 1',
  /// …). Empty for a single route fetched via getRoute.
  final String label;
}

/// Risk score of one route: the summed typical-weekday risk score of
/// the cameras within [nearM] of it (the same 300 m rule the Route
/// screen uses for its near-route list). Lower is safer. Uses the
/// camera's stored typical score, so scoring costs no backend calls.
({double score, int cameraCount}) scoreRoute(
  RouteResult route,
  List<Intersection> cameras, {
  double nearM = 300,
}) {
  final step = (route.points.length / 100).ceil().clamp(1, 1000);
  final seen = <String>{};
  var score = 0.0;
  for (var i = 0; i < route.points.length; i += step) {
    final p = route.points[i];
    for (final cam in cameras) {
      if (cam.latitude == null || cam.longitude == null) continue;
      if (seen.contains(cam.cameraId)) continue;
      final d = RouteService.distanceM(
        p,
        LatLngPoint(cam.latitude!, cam.longitude!),
      );
      if (d <= nearM) {
        seen.add(cam.cameraId);
        score += cam.typicalWeekdayScore;
      }
    }
  }
  return (score: score, cameraCount: seen.length);
}

/// Hazard level of one route segment, from the risk of the cameras
/// near it. Names match the task wording (Safe / Caution / Extreme
/// Camera Risk); the thresholds are the backend's, not invented here
/// — see [routeSegmentYellowMin]/[routeSegmentRedMin].
enum HazardLevel { safe, caution, extreme }

/// One coloured stretch of a route: the consecutive points it covers,
/// the worst (highest) typical-weekday risk score of any camera within
/// [nearM] of those points (0 when no camera is near), and the hazard
/// level derived from that score. A segment is drawn as one polyline;
/// consecutive segments share their boundary point so the line is
/// continuous on the map.
class RouteSegment {
  const RouteSegment({
    required this.points,
    required this.worstScore,
    required this.level,
  });
  final List<LatLngPoint> points;

  /// Highest typicalWeekdayScore of a camera near this segment, 0
  /// when none is near. This is the backend's 0–1 risk_score for that
  /// camera (clip(typicalWeekdayPred / 35, 0, 1)).
  final double worstScore;
  final HazardLevel level;
}

/// Map-marker colour cut-offs on the 0–1 risk_score scale, reused for
/// route segments so a segment matches the colour of the camera marker
/// that caused it (see lib/services/risk.dart `markerYellowMin` /
/// `markerRedMin` — these two constants MUST stay equal to those; a
/// test in test/routing_test.dart pins that).
///
/// Backend sources (all in the repo, read before writing these):
/// - backend/config.py: DAILY_SCORE_SCALE = 35.0, i.e.
///   risk_score = clip(daily_prediction / 35, 0, 1); DAILY_BAND_LOW_MAX
///   = 4.0, DAILY_BAND_HIGH_MIN = 10.0 (daily LOW <4, MEDIUM 4–<10,
///   HIGH >=10 violations/day).
/// - risk.py + data/processed/risk_thresholds.json: the same numbers,
///   derived from the winning model's holdout predictions
///   (med_cut = 4 = p50, high_cut = 10 = p90, score_scale = 35 = p99
///   rounded up to the nearest 5).
/// - app/lib/services/risk.dart + app/README.md ("PDF thresholds"):
///   map markers are Green <40%, Yellow 40–70%, Red >70% on that
///   0–1 risk_score scale.
///
/// Mapping to Green / Yellow / Red (no new thresholds invented):
/// the route only has each camera's typical-weekday 0–1 score — the
/// same value the map markers are coloured from — so segments use
/// exactly the marker cut-offs. In daily-prediction terms (score × 35):
/// Green means the worst nearby camera predicts < 14 violations/day,
/// Yellow 14–24.5/day, Red > 24.5/day. The daily LOW/MEDIUM/HIGH
/// bands (4 / 10 per day) are NOT used here: they label a camera's own
/// prediction, and applying them to segments would colour almost every
/// camera stretch yellow-or-red; the hourly bands (LOW <0.1, MEDIUM
/// 0.1–<0.5, HIGH >=0.5/hour — hourly_bands_derivation.json,
/// HOURLY_BANDS_FINDINGS.md) are not used either, because the route
/// has no per-hour predictions, only typical-weekday scores.
const double routeSegmentYellowMin = 0.40;
const double routeSegmentRedMin = 0.70;

/// Hazard level for a 0–1 risk score, using the backend marker
/// cut-offs above: Red only above 0.70, Yellow from 0.40, else Green.
/// A score of 0 (no camera near) is Safe.
HazardLevel hazardLevelForScore(double riskScore) {
  if (riskScore > routeSegmentRedMin) return HazardLevel.extreme;
  if (riskScore >= routeSegmentYellowMin) return HazardLevel.caution;
  return HazardLevel.safe;
}

/// Slice [route] into coloured segments: consecutive chunks of
/// [chunk] points (sharing their boundary point so the drawn line is
/// continuous). Each segment's colour comes from the worst
/// (highest-score) camera within [nearM] of any point in it — the
/// same 300 m rule the Route screen uses for its near-route list and
/// [scoreRoute] uses. Works identically for OSRM and Google routes:
/// both are just point lists by the time they reach this function.
///
/// Edge cases: an empty route or a single-point route has no line to
/// draw and returns [] (never crashes); a route with no cameras near
/// it (or an empty camera list) returns all-[HazardLevel.safe]
/// segments with worstScore 0 — the safe colour, never a fallback
/// blue; cameras without coordinates are skipped.
List<RouteSegment> colorRouteSegments(
  RouteResult route,
  List<Intersection> cameras, {
  double nearM = 300,
  int chunk = 10,
}) {
  final points = route.points;
  if (points.length < 2) return [];
  final segments = <RouteSegment>[];
  for (var start = 0; start < points.length - 1; start += chunk) {
    final end = math.min(start + chunk, points.length - 1);
    final segmentPoints = points.sublist(start, end + 1);
    var worst = 0.0;
    for (final p in segmentPoints) {
      for (final cam in cameras) {
        if (cam.latitude == null || cam.longitude == null) continue;
        if (RouteService.distanceM(
              p,
              LatLngPoint(cam.latitude!, cam.longitude!),
            ) <=
            nearM) {
          if (cam.typicalWeekdayScore > worst) {
            worst = cam.typicalWeekdayScore;
          }
        }
      }
    }
    segments.add(
      RouteSegment(
        points: segmentPoints,
        worstScore: worst,
        level: hazardLevelForScore(worst),
      ),
    );
  }
  return segments;
}

/// One camera near a route, as found by [camerasAlongRoute]: the
/// camera itself, how far it sits from the route line ([distanceM],
/// measured to the nearest point on the nearest segment — not just
/// to a route vertex), and how far along the route that nearest
/// point is ([progressM] metres from the route start, so a list
/// sorted by it reads in driving order).
class CameraAlongRoute {
  const CameraAlongRoute({
    required this.camera,
    required this.distanceM,
    required this.progressM,
  });

  final Intersection camera;

  /// Metres from the camera to the closest point on the route.
  final double distanceM;

  /// Metres along the route (from its first point) to that closest
  /// point.
  final double progressM;

  // Convenience pass-throughs for building a saved-route camera
  // snapshot (SavedRouteCamera in lib/services/saved_route_service.dart)
  // without reaching through [camera] every time.
  String get cameraId => camera.cameraId;
  String get name => camera.intersection;

  /// Typical-weekday band (LOW / MEDIUM / HIGH) — the same band the
  /// route screen's near-route list is scored from.
  String get band => camera.typicalWeekdayBand;

  /// Typical-weekday 0–1 risk score.
  double get score => camera.typicalWeekdayScore;
}

/// Cameras within [nearM] metres of [route], in driving order
/// (ascending [CameraAlongRoute.progressM]).
///
/// Distance is measured to the route SEGMENTS, not just its
/// vertices: a camera beside the middle of a long straight stretch
/// counts even when both endpoints are kilometres away. (The older
/// vertex-sampling in [scoreRoute]/[colorRouteSegments] can miss
/// exactly that case; this function is the precise version, used
/// when a route is saved so its camera list is right.)
///
/// Each camera appears at most once: duplicates in [cameras] (same
/// cameraId) collapse to the entry closest to the route, and a
/// camera near several segments keeps its closest approach (ties go
/// to the earlier progress). Cameras without coordinates are
/// skipped. An empty route returns []; a single-point route measures
/// distance to that point with progress 0.
///
/// Geometry: points are projected to local metres (equirectangular
/// around the route's first point — accurate to well under a metre
/// at Chicago route scales) and each camera is projected onto every
/// segment. Cost is O(cameras × segments), fine for the app's ~300
/// cameras against an OSRM/Google polyline.
List<CameraAlongRoute> camerasAlongRoute(
  RouteResult route,
  List<Intersection> cameras, {
  double nearM = 200,
}) {
  final points = route.points;
  if (points.isEmpty || cameras.isEmpty || nearM < 0) return [];

  // Local metre projection around the first route point.
  final origin = points.first;
  final cosLat = math.cos(origin.latitude * math.pi / 180);
  const earthR = 6371000.0;
  ({double x, double y}) project(double lat, double lng) => (
    x: (lng - origin.longitude) * math.pi / 180 * earthR * cosLat,
    y: (lat - origin.latitude) * math.pi / 180 * earthR,
  );

  final projected = [for (final p in points) project(p.latitude, p.longitude)];
  // Cumulative length at each vertex, for progress along the route.
  final cumulative = List<double>.filled(points.length, 0);
  for (var i = 1; i < points.length; i++) {
    final dx = projected[i].x - projected[i - 1].x;
    final dy = projected[i].y - projected[i - 1].y;
    cumulative[i] = cumulative[i - 1] + math.sqrt(dx * dx + dy * dy);
  }

  final best = <String, CameraAlongRoute>{};
  for (final cam in cameras) {
    if (cam.latitude == null || cam.longitude == null) continue;
    final c = project(cam.latitude!, cam.longitude!);
    var bestDistance = double.infinity;
    var bestProgress = 0.0;
    if (points.length == 1) {
      final dx = c.x - projected[0].x;
      final dy = c.y - projected[0].y;
      bestDistance = math.sqrt(dx * dx + dy * dy);
    } else {
      for (var i = 0; i < points.length - 1; i++) {
        final a = projected[i];
        final b = projected[i + 1];
        final abx = b.x - a.x;
        final aby = b.y - a.y;
        final lenSq = abx * abx + aby * aby;
        // Closest point on segment a→b: t clamped to [0, 1] so the
        // projection never runs past the segment ends. A zero-length
        // segment (duplicate consecutive points) collapses to a.
        final t = lenSq == 0
            ? 0.0
            : (((c.x - a.x) * abx + (c.y - a.y) * aby) / lenSq).clamp(0.0, 1.0);
        final dx = c.x - (a.x + t * abx);
        final dy = c.y - (a.y + t * aby);
        final distance = math.sqrt(dx * dx + dy * dy);
        final progress =
            cumulative[i] + t * (cumulative[i + 1] - cumulative[i]);
        if (distance < bestDistance ||
            (distance == bestDistance && progress < bestProgress)) {
          bestDistance = distance;
          bestProgress = progress;
        }
      }
    }
    if (bestDistance > nearM) continue;
    final found = CameraAlongRoute(
      camera: cam,
      distanceM: bestDistance,
      progressM: bestProgress,
    );
    final existing = best[cam.cameraId];
    if (existing == null ||
        found.distanceM < existing.distanceM ||
        (found.distanceM == existing.distanceM &&
            found.progressM < existing.progressM)) {
      best[cam.cameraId] = found;
    }
  }

  final out = best.values.toList()
    ..sort((a, b) {
      final byProgress = a.progressM.compareTo(b.progressM);
      if (byProgress != 0) return byProgress;
      final byDistance = a.distanceM.compareTo(b.distanceM);
      if (byDistance != 0) return byDistance;
      return a.cameraId.compareTo(b.cameraId);
    });
  return out;
}

class RoutingException implements Exception {
  RoutingException(this.message);
  final String message;
  @override
  String toString() => 'RoutingException: $message';
}

class RouteService {
  RouteService({http.Client? httpClient, this.googleMapsApiKey = ''})
    : _http = httpClient ?? http.Client();

  final http.Client _http;
  final String googleMapsApiKey;

  static const String _osrmBase = 'https://router.project-osrm.org';

  Future<RouteResult> getRoute(LatLngPoint from, LatLngPoint to) async {
    final routes = await getRoutes(from, to);
    return routes.first;
  }

  /// Route comparison (Exclusive): the fastest route plus up to
  /// [alternatives] alternatives, each labelled for the comparison
  /// UI. OSRM takes `alternatives=N` (main + N); Google takes
  /// `alternatives=true`. When the provider returns only one route,
  /// the list has one entry — the comparison UI then hides itself.
  /// Same fallback as getRoute: OSRM first, Google when OSRM fails
  /// and a key is configured.
  Future<List<RouteResult>> getRoutes(
    LatLngPoint from,
    LatLngPoint to, {
    int alternatives = 2,
  }) async {
    try {
      return await _osrmRoutes(from, to, alternatives: alternatives);
    } on Exception catch (e) {
      if (googleMapsApiKey.isEmpty) {
        throw RoutingException(
          'OSRM routing failed ($e). Google Directions fallback needs '
          'a Google Maps API key in lib/config.dart with the Directions '
          'API enabled — see README.',
        );
      }
      try {
        return await _googleRoutes(from, to);
      } on Exception catch (g) {
        throw RoutingException(
          'OSRM failed ($e) and Google Directions also failed ($g). '
          'Check the route endpoints in a browser: '
          '$_osrmBase/route/v1/driving/'
          '${from.longitude},${from.latitude};${to.longitude},${to.latitude}',
        );
      }
    }
  }

  Future<List<RouteResult>> _osrmRoutes(
    LatLngPoint from,
    LatLngPoint to, {
    int alternatives = 2,
  }) async {
    final uri = Uri.parse(
      '$_osrmBase/route/v1/driving/'
      '${from.longitude},${from.latitude};${to.longitude},${to.latitude}'
      '?overview=full&geometries=geojson&alternatives=$alternatives',
    );
    final resp = await _http.get(uri).timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw RoutingException('OSRM HTTP ${resp.statusCode}');
    }
    final Map<String, dynamic> json =
        jsonDecode(resp.body) as Map<String, dynamic>;
    if (json['code'] != 'Ok') {
      throw RoutingException('OSRM: ${json['message'] ?? json['code']}');
    }
    final List<dynamic> routes = (json['routes'] as List?) ?? [];
    if (routes.isEmpty) throw RoutingException('OSRM returned no routes.');
    final out = <RouteResult>[];
    for (var i = 0; i < routes.length; i++) {
      final Map<String, dynamic> route = routes[i] as Map<String, dynamic>;
      final Map<String, dynamic> geometry = (route['geometry'] as Map)
          .cast<String, dynamic>();
      final List<dynamic> coords = (geometry['coordinates'] as List?) ?? [];
      final points = coords.map((c) {
        final List<dynamic> pair = c as List<dynamic>;
        return LatLngPoint(
          (pair[1] as num).toDouble(),
          (pair[0] as num).toDouble(),
        );
      }).toList();
      if (points.isEmpty) continue;
      out.add(
        RouteResult(
          points: points,
          distanceM: (route['distance'] as num? ?? 0).toDouble(),
          durationS: (route['duration'] as num? ?? 0).toDouble(),
          source: 'OSRM',
          label: i == 0 ? 'Fastest' : 'Alternative $i',
        ),
      );
    }
    if (out.isEmpty) throw RoutingException('OSRM route has no geometry.');
    return out;
  }

  Future<List<RouteResult>> _googleRoutes(
    LatLngPoint from,
    LatLngPoint to,
  ) async {
    final uri = Uri.https('maps.googleapis.com', '/maps/api/directions/json', {
      'origin': '${from.latitude},${from.longitude}',
      'destination': '${to.latitude},${to.longitude}',
      'alternatives': 'true',
      'key': googleMapsApiKey,
    });
    final resp = await _http.get(uri).timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw RoutingException('Google Directions HTTP ${resp.statusCode}');
    }
    final Map<String, dynamic> json =
        jsonDecode(resp.body) as Map<String, dynamic>;
    if (json['status'] != 'OK') {
      throw RoutingException(
        'Google Directions: ${json['status']} — ${json['error_message'] ?? ''}',
      );
    }
    final List<dynamic> routes = (json['routes'] as List?) ?? [];
    if (routes.isEmpty) {
      throw RoutingException('Google Directions returned no routes.');
    }
    final out = <RouteResult>[];
    for (var i = 0; i < routes.length; i++) {
      final Map<String, dynamic> route = routes[i] as Map<String, dynamic>;
      final List<dynamic> legs = (route['legs'] as List?) ?? [];
      double distanceM = 0;
      double durationS = 0;
      for (final leg in legs) {
        final Map<String, dynamic> l = leg as Map<String, dynamic>;
        distanceM += ((l['distance'] as Map?)?['value'] as num? ?? 0)
            .toDouble();
        durationS += ((l['duration'] as Map?)?['value'] as num? ?? 0)
            .toDouble();
      }
      final String polyline =
          ((route['overview_polyline'] as Map?)?['points'] ?? '').toString();
      final points = _decodePolyline(polyline);
      if (points.isEmpty) continue;
      out.add(
        RouteResult(
          points: points,
          distanceM: distanceM,
          durationS: durationS,
          source: 'Google Directions',
          label: i == 0 ? 'Fastest' : 'Alternative $i',
        ),
      );
    }
    if (out.isEmpty) {
      throw RoutingException('Google Directions returned no geometry.');
    }
    return out;
  }

  /// Google encoded-polyline decoder (standard algorithm).
  static List<LatLngPoint> _decodePolyline(String encoded) {
    final List<LatLngPoint> points = [];
    var index = 0;
    var lat = 0;
    var lng = 0;
    while (index < encoded.length) {
      var shift = 0;
      var result = 0;
      int b;
      do {
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final dlat = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      lat += dlat;
      shift = 0;
      result = 0;
      do {
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final dlng = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      lng += dlng;
      points.add(LatLngPoint(lat / 1e5, lng / 1e5));
    }
    return points;
  }

  /// Haversine distance in metres — used to find cameras near a route.
  static double distanceM(LatLngPoint a, LatLngPoint b) {
    const r = 6371000.0;
    final dLat = (b.latitude - a.latitude) * math.pi / 180;
    final dLon = (b.longitude - a.longitude) * math.pi / 180;
    final la1 = a.latitude * math.pi / 180;
    final la2 = b.latitude * math.pi / 180;
    final h =
        math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(la1) * math.cos(la2) * math.sin(dLon / 2) * math.sin(dLon / 2);
    return 2 * r * math.asin(math.sqrt(h));
  }
}
