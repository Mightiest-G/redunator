// Routing tests: OSRM parsing, Google polyline decoding, haversine.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/api/routing.dart';
import 'package:redunator/services/risk.dart';

Intersection _camera(String id, double lat, double lng, double score) =>
    Intersection(
      cameraId: id,
      intersection: id,
      latitude: lat,
      longitude: lng,
      typicalWeekdayPred: score * 35,
      typicalWeekendPred: 0,
      typicalWeekdayBand: '',
      typicalWeekendBand: '',
      typicalWeekdayScore: score,
      typicalWeekendScore: 0,
      actualTestMean: null,
      camMeanPreTest: null,
    );

RouteResult _route(List<LatLngPoint> points) =>
    RouteResult(points: points, distanceM: 1000, durationS: 60, source: 'OSRM');

void main() {
  group('RouteService', () {
    test('OSRM response parses to points + distance + duration', () async {
      final service = RouteService(
        httpClient: MockClient((req) async {
          expect(req.url.host, 'router.project-osrm.org');
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'routes': [
                {
                  'distance': 1200.5,
                  'duration': 300.25,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [-87.6298, 41.8781],
                      [-87.6396, 41.9402],
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }),
      );
      final route = await service.getRoute(
        const LatLngPoint(41.8781, -87.6298),
        const LatLngPoint(41.9402, -87.6396),
      );
      expect(route.source, 'OSRM');
      expect(route.distanceM, 1200.5);
      expect(route.durationS, 300.25);
      expect(route.points.length, 2);
      expect(route.points.first.latitude, closeTo(41.8781, 1e-6));
      expect(route.points.last.longitude, closeTo(-87.6396, 1e-6));
    });

    test('OSRM failure falls back to Google when a key is set', () async {
      var calls = 0;
      final service = RouteService(
        googleMapsApiKey: 'test-key',
        httpClient: MockClient((req) async {
          calls++;
          if (req.url.host == 'router.project-osrm.org') {
            return http.Response('{"code":"NoRoute"}', 200);
          }
          expect(req.url.host, 'maps.googleapis.com');
          // Encoded polyline for (38.5,-120.2) (39.1,-120.95) (40.7,-120.95)
          // — the canonical example from Google's polyline docs.
          return http.Response(
            jsonEncode({
              'status': 'OK',
              'routes': [
                {
                  'legs': [
                    {
                      'distance': {'value': 1000},
                      'duration': {'value': 120},
                    },
                  ],
                  'overview_polyline': {
                    'points': '_p~iF~ps|U_ulLnnqC_mqNvxq`@',
                  },
                },
              ],
            }),
            200,
          );
        }),
      );
      final route = await service.getRoute(
        const LatLngPoint(38.5, -120.2),
        const LatLngPoint(40.7, -120.95),
      );
      expect(route.source, 'Google Directions');
      expect(route.points.length, 3);
      expect(route.points.first.latitude, closeTo(38.5, 1e-4));
      expect(calls, 2);
    });

    test(
      'OSRM failure without a key throws a helpful RoutingException',
      () async {
        final service = RouteService(
          httpClient: MockClient((req) async {
            return http.Response('Service Unavailable', 503);
          }),
        );
        expect(
          () => service.getRoute(
            const LatLngPoint(41.8781, -87.6298),
            const LatLngPoint(41.9402, -87.6396),
          ),
          throwsA(
            isA<RoutingException>().having(
              (e) => e.message,
              'message',
              contains('Google Maps API key'),
            ),
          ),
        );
      },
    );

    test('getRoutes returns labelled alternatives from OSRM', () async {
      final service = RouteService(
        httpClient: MockClient((req) async {
          expect(req.url.queryParameters['alternatives'], '2');
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'routes': [
                {
                  'distance': 1200.5,
                  'duration': 300.25,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [-87.6298, 41.8781],
                      [-87.6396, 41.9402],
                    ],
                  },
                },
                {
                  'distance': 1800.0,
                  'duration': 420.0,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [-87.6298, 41.8781],
                      [-87.6500, 41.9100],
                      [-87.6396, 41.9402],
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }),
      );
      final routes = await service.getRoutes(
        const LatLngPoint(41.8781, -87.6298),
        const LatLngPoint(41.9402, -87.6396),
      );
      expect(routes.length, 2);
      expect(routes[0].label, 'Fastest');
      expect(routes[1].label, 'Alternative 1');
      expect(routes[1].distanceM, 1800.0);
    });

    test('scoreRoute sums typical risk of cameras near the route', () {
      final route = RouteResult(
        points: const [
          LatLngPoint(41.8781, -87.6298),
          LatLngPoint(41.9402, -87.6396),
        ],
        distanceM: 1200.5,
        durationS: 300.25,
        source: 'OSRM',
      );
      final cameras = [
        Intersection(
          cameraId: '1413',
          intersection: 'NEAR START',
          latitude: 41.8785,
          longitude: -87.6300,
          typicalWeekdayPred: 53,
          typicalWeekendPred: 40,
          typicalWeekdayBand: 'HIGH',
          typicalWeekendBand: 'HIGH',
          typicalWeekdayScore: 1.0,
          typicalWeekendScore: 0.9,
          actualTestMean: null,
          camMeanPreTest: null,
        ),
        Intersection(
          cameraId: '9999',
          intersection: 'FAR AWAY',
          latitude: 41.0,
          longitude: -87.0,
          typicalWeekdayPred: 53,
          typicalWeekendPred: 40,
          typicalWeekdayBand: 'HIGH',
          typicalWeekendBand: 'HIGH',
          typicalWeekdayScore: 1.0,
          typicalWeekendScore: 0.9,
          actualTestMean: null,
          camMeanPreTest: null,
        ),
      ];
      final (score: score, cameraCount: count) = scoreRoute(route, cameras);
      expect(count, 1);
      expect(score, closeTo(1.0, 1e-9));
    });

    test('haversine distance: downtown to Belmont ~7 km', () {
      final d = RouteService.distanceM(
        const LatLngPoint(41.8781, -87.6298),
        const LatLngPoint(41.9402, -87.6396),
      );
      expect(d, greaterThan(6000));
      expect(d, lessThan(8000));
    });
  });

  group('colorRouteSegments', () {
    // 30 points stepping ~1.1 km apart in latitude, so each 10-point
    // chunk sits kilometres from the next: a camera placed on one
    // chunk cannot bleed into another (300 m rule).
    List<LatLngPoint> longRoute() =>
        List.generate(30, (i) => LatLngPoint(41.8781 + i * 0.01, -87.6298));

    test('segment thresholds match the marker cut-offs in risk.dart', () {
      // Guards the documented mapping: segments must use the same
      // backend PDF thresholds (green <40%, yellow 40–70%, red >70%
      // on risk_score) as the map markers.
      expect(routeSegmentYellowMin, markerYellowMin);
      expect(routeSegmentRedMin, markerRedMin);
    });

    test('hazardLevelForScore boundaries: 0.40 yellow, 0.70 yellow, '
        '0.71 red', () {
      expect(hazardLevelForScore(0.0), HazardLevel.safe);
      expect(hazardLevelForScore(0.39), HazardLevel.safe);
      expect(hazardLevelForScore(0.40), HazardLevel.caution);
      expect(hazardLevelForScore(0.70), HazardLevel.caution);
      expect(hazardLevelForScore(0.71), HazardLevel.extreme);
      expect(hazardLevelForScore(1.0), HazardLevel.extreme);
    });

    test('mixed-risk route produces all three colours', () {
      final cameras = [
        _camera('low', 41.8781 + 5 * 0.01, -87.6298, 0.20),
        _camera('mid', 41.8781 + 15 * 0.01, -87.6298, 0.50),
        _camera('high', 41.8781 + 25 * 0.01, -87.6298, 0.85),
      ];
      final segments = colorRouteSegments(_route(longRoute()), cameras);
      expect(segments.length, 3);
      expect(segments.map((s) => s.level).toList(), [
        HazardLevel.safe,
        HazardLevel.caution,
        HazardLevel.extreme,
      ]);
      expect(segments[0].worstScore, closeTo(0.20, 1e-9));
      expect(segments[1].worstScore, closeTo(0.50, 1e-9));
      expect(segments[2].worstScore, closeTo(0.85, 1e-9));
      // Consecutive segments share their boundary point, so the drawn
      // line is continuous.
      expect(segments[0].points.last, segments[1].points.first);
      expect(segments[1].points.last, segments[2].points.first);
    });

    test('worst camera in a segment wins', () {
      final cameras = [
        _camera('low', 41.8781 + 5 * 0.01, -87.6298, 0.20),
        _camera('high', 41.8781 + 6 * 0.01, -87.6298, 0.90),
      ];
      final segments = colorRouteSegments(_route(longRoute()), cameras);
      expect(segments[0].level, HazardLevel.extreme);
      expect(segments[0].worstScore, closeTo(0.90, 1e-9));
      expect(segments[1].level, HazardLevel.safe);
      expect(segments[2].level, HazardLevel.safe);
    });

    test('camera beyond 300 m is ignored; camera within 300 m counts', () {
      // 0.0036° latitude ≈ 400 m; 0.001° ≈ 111 m.
      final cameras = [
        _camera('far', 41.8781 + 5 * 0.01 + 0.0036, -87.6298, 0.90),
        _camera('near', 41.8781 + 15 * 0.01 + 0.001, -87.6298, 0.50),
      ];
      final segments = colorRouteSegments(_route(longRoute()), cameras);
      expect(segments[0].level, HazardLevel.safe);
      expect(segments[0].worstScore, 0.0);
      expect(segments[1].level, HazardLevel.caution);
    });

    test('no-data route defaults to safe, never crashes', () {
      final segments = colorRouteSegments(_route(longRoute()), const []);
      expect(segments.length, 3);
      for (final s in segments) {
        expect(s.level, HazardLevel.safe);
        expect(s.worstScore, 0.0);
      }
      // Same for a route far from every camera.
      final far = colorRouteSegments(_route(longRoute()), [
        _camera('elsewhere', 41.0, -87.0, 1.0),
      ]);
      expect(far.every((s) => s.level == HazardLevel.safe), isTrue);
    });

    test('single-point and empty routes return no segments', () {
      expect(
        colorRouteSegments(_route(const [LatLngPoint(41.8781, -87.6298)]), [
          _camera('x', 41.8781, -87.6298, 1.0),
        ]),
        isEmpty,
      );
      expect(colorRouteSegments(_route(const []), const []), isEmpty);
    });

    test('cameras without coordinates are skipped', () {
      final noCoords = Intersection(
        cameraId: 'ghost',
        intersection: 'ghost',
        latitude: null,
        longitude: null,
        typicalWeekdayPred: 53,
        typicalWeekendPred: 0,
        typicalWeekdayBand: 'HIGH',
        typicalWeekendBand: '',
        typicalWeekdayScore: 1.0,
        typicalWeekendScore: 0,
        actualTestMean: null,
        camMeanPreTest: null,
      );
      final segments = colorRouteSegments(_route(longRoute()), [noCoords]);
      expect(segments.every((s) => s.level == HazardLevel.safe), isTrue);
    });

    test('works for both route sources: OSRM shape and Google shape', () {
      // OSRM full overview: many points. Google overview_polyline:
      // few points (3 here) — still one valid segment.
      final osrm = colorRouteSegments(_route(longRoute()), [
        _camera('high', 41.8781 + 25 * 0.01, -87.6298, 0.85),
      ]);
      expect(osrm.length, 3);
      expect(osrm.last.level, HazardLevel.extreme);

      final google = RouteResult(
        points: const [
          LatLngPoint(38.5, -120.2),
          LatLngPoint(39.1, -120.95),
          LatLngPoint(40.7, -120.95),
        ],
        distanceM: 1000,
        durationS: 120,
        source: 'Google Directions',
        label: 'Fastest',
      );
      final googleSegs = colorRouteSegments(google, [
        _camera('mid', 39.1, -120.95, 0.5),
      ]);
      expect(googleSegs.length, 1);
      expect(googleSegs.first.level, HazardLevel.caution);
      expect(googleSegs.first.points.length, 3);
    });

    test('each compared route keeps its own segments', () {
      final cameras = [_camera('hot', 41.8781 + 25 * 0.01, -87.6298, 0.9)];
      final fast = _route(longRoute());
      // Alternative route that stays far from the hot camera.
      final alt = _route(
        List.generate(30, (i) => LatLngPoint(41.8781 + i * 0.01, -87.0)),
      );
      final fastSegs = colorRouteSegments(fast, cameras);
      final altSegs = colorRouteSegments(alt, cameras);
      expect(fastSegs.last.level, HazardLevel.extreme);
      expect(altSegs.every((s) => s.level == HazardLevel.safe), isTrue);
    });
  });

  group('camerasAlongRoute', () {
    // One long eastbound segment, ~3.3 km: (41.8781,-87.6298) →
    // (41.8781,-87.5898). 0.001° latitude ≈ 111 m; 0.01° longitude
    // at Chicago ≈ 827 m.
    final eastbound = _route(const [
      LatLngPoint(41.8781, -87.6298),
      LatLngPoint(41.8781, -87.5898),
    ]);

    test('camera beside a segment midpoint counts, not just vertices', () {
      // ~111 m north of the midpoint: within 200 m of the SEGMENT,
      // but ~1.65 km from either vertex — vertex sampling misses it.
      final found = camerasAlongRoute(eastbound, [
        _camera('mid', 41.8791, -87.6098, 0.5),
      ]);
      expect(found.length, 1);
      expect(found.single.cameraId, 'mid');
      expect(found.single.distanceM, closeTo(111, 5));
      expect(found.single.progressM, closeTo(1650, 60));
      expect(found.single.score, 0.5);
    });

    test('ordered by progress along the route, not input order', () {
      final found = camerasAlongRoute(eastbound, [
        _camera('late', 41.8781, -87.5998, 0.5), // ~2.48 km in
        _camera('early', 41.8781, -87.6198, 0.5), // ~0.83 km in
        _camera('middle', 41.8781, -87.6098, 0.5), // ~1.65 km in
      ]);
      expect(found.map((c) => c.cameraId), ['early', 'middle', 'late']);
      expect(found[0].progressM, lessThan(found[1].progressM));
      expect(found[1].progressM, lessThan(found[2].progressM));
    });

    test('progress accumulates across segments (L-shaped route)', () {
      // North ~1.11 km, then east ~0.83 km. A camera at the far end
      // must report progress past the corner, not its straight-line
      // distance from the start.
      final ell = _route(const [
        LatLngPoint(41.8781, -87.6298),
        LatLngPoint(41.8881, -87.6298),
        LatLngPoint(41.8881, -87.6198),
      ]);
      final found = camerasAlongRoute(ell, [
        _camera('end', 41.8881, -87.6198, 0.5),
        _camera('corner', 41.8881, -87.6298, 0.5),
      ]);
      expect(found.map((c) => c.cameraId), ['corner', 'end']);
      expect(found[0].progressM, closeTo(1112, 30));
      expect(found[1].progressM, closeTo(1112 + 827, 40));
    });

    test('duplicate cameraIds collapse to the closest entry', () {
      final found = camerasAlongRoute(eastbound, [
        _camera('dup', 41.8796, -87.6098, 0.5), // ~167 m away
        _camera('dup', 41.8786, -87.6098, 0.5), // ~56 m away
      ]);
      expect(found.length, 1);
      expect(found.single.distanceM, closeTo(56, 5));
    });

    test('nearM defaults to 200 and can be widened/narrowed', () {
      // ~278 m north of the midpoint (0.0025° latitude).
      final cameras = [_camera('off', 41.8806, -87.6098, 0.5)];
      expect(camerasAlongRoute(eastbound, cameras), isEmpty);
      expect(camerasAlongRoute(eastbound, cameras, nearM: 300).length, 1);
      // ~111 m away is out when nearM is 100.
      final closer = [_camera('near', 41.8791, -87.6098, 0.5)];
      expect(camerasAlongRoute(eastbound, closer, nearM: 100), isEmpty);
    });

    test('camera past the route end measures to the endpoint', () {
      // ~111 m east of the final point: closest route point is the
      // endpoint itself, progress = full route length.
      final found = camerasAlongRoute(eastbound, [
        _camera('past', 41.8781, -87.58845, 0.5),
      ]);
      expect(found.length, 1);
      expect(found.single.distanceM, closeTo(111, 10));
      expect(found.single.progressM, closeTo(3300, 80));
    });

    test('empty route, single point, and coord-less cameras', () {
      final cam = _camera('x', 41.8781, -87.6298, 0.5);
      expect(camerasAlongRoute(_route(const []), [cam]), isEmpty);
      expect(camerasAlongRoute(eastbound, const []), isEmpty);

      final single = camerasAlongRoute(
        _route(const [LatLngPoint(41.8781, -87.6298)]),
        [_camera('here', 41.8791, -87.6298, 0.5)],
      );
      expect(single.length, 1);
      expect(single.single.progressM, 0);
      expect(single.single.distanceM, closeTo(111, 5));

      final ghost = Intersection(
        cameraId: 'ghost',
        intersection: 'ghost',
        latitude: null,
        longitude: null,
        typicalWeekdayPred: 0,
        typicalWeekendPred: 0,
        typicalWeekdayBand: '',
        typicalWeekendBand: '',
        typicalWeekdayScore: 0.5,
        typicalWeekendScore: 0,
        actualTestMean: null,
        camMeanPreTest: null,
      );
      expect(camerasAlongRoute(eastbound, [ghost]), isEmpty);
    });
  });
}
