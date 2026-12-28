// Live conditions + camera status + camera reports: tolerant
// /live/conditions parsing, graceful absence, structured report
// with /user_report fallback, and privacy-safe request bodies.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:redunator/api/client.dart';
import 'package:redunator/api/models.dart';

Map<String, dynamic> _conditionsJson() => {
  'at': '2026-12-28T12:00:00-06:00',
  'weather': {
    'summary': 'light snow',
    'temperature_c': -2,
    'precipitation_mm': 0.4,
    'snowfall_cm': 0.8,
    'wind_speed_kmh': 32,
  },
  'traffic': {
    'level': 'heavy',
    'delay_minutes': 18,
    'incidents': [
      {'summary': 'crash on the Dan Ryan'},
    ],
  },
  'school_zone': {
    'active': true,
    'zones': ['STATE AND 79TH'],
  },
  'cameras': [
    {
      'camera_id': '1',
      'intersection': 'STATE AND 79TH',
      'status': 'flashing',
      'source': 'user_report',
    },
    {'camera_id': '2', 'intersection': 'HALSTED AND 95TH', 'status': 'active'},
    {'camera_id': '3', 'status': 'out_of_service'},
  ],
  'advisories': ['Closure on 79th near State'],
};

void main() {
  group('LiveConditions.fromJson', () {
    test('parses nested blocks and camera statuses', () {
      final c = LiveConditions.fromJson(_conditionsJson());
      expect(c.available, isTrue);
      expect(c.weather.summary, 'light snow');
      expect(c.weather.isSevere, isTrue); // snowfall > 0
      expect(c.traffic.level, 'heavy');
      expect(c.traffic.isHeavy, isTrue);
      expect(c.schoolZone.active, isTrue);
      expect(c.statusFor('1')!.kind, CameraStatusKind.flashing);
      expect(c.statusFor('2')!.kind, CameraStatusKind.active);
      expect(c.statusFor('3')!.kind, CameraStatusKind.outOfService);
      expect(c.attentionFor(['1', '2']).map((s) => s.cameraId), ['1']);
      expect(c.advisories, ['Closure on 79th near State']);
    });

    test('tolerates flat spellings and camera status maps', () {
      final c = LiveConditions.fromJson({
        'precipitation_mm': 3.5,
        'wind_kmh': 55,
        'school_zone_active': false,
        'camera_status': {'9': 'removed', '10': 'new'},
      });
      expect(c.available, isTrue);
      expect(c.weather.precipitationMm, 3.5);
      expect(c.weather.isSevere, isTrue);
      expect(c.schoolZone.active, isFalse);
      expect(c.statusFor('9')!.kind, CameraStatusKind.removed);
      expect(c.statusFor('10')!.kind, CameraStatusKind.newlyReported);
    });

    test('backend saying not configured reads as unavailable', () {
      final c = LiveConditions.fromJson({
        'available': false,
        'reason': 'no feeds configured',
      });
      expect(c.available, isFalse);
      expect(c.unavailableReason, 'no feeds configured');
      expect(c.spokenSummary(), contains('not available'));
    });

    test('spoken summary focuses and stays honest when empty', () {
      final c = LiveConditions.fromJson(_conditionsJson());
      expect(c.spokenSummary(focus: 'weather'), contains('light snow'));
      expect(c.spokenSummary(focus: 'traffic'), contains('traffic is heavy'));
      expect(
        c.spokenSummary(focus: 'school_zone'),
        contains('school zones are active'),
      );
      expect(
        c.spokenSummary(focus: 'camera_status'),
        contains('STATE AND 79TH is flashing'),
      );
      final empty = LiveConditions.fromJson({});
      expect(empty.spokenSummary(), contains('ordinary'));
      expect(
        empty.spokenSummary(focus: 'weather'),
        contains('No weather report'),
      );
    });

    test('status wire spellings normalize, unknown stays unknown', () {
      expect(
        cameraStatusKindFromWire('Out of Service'),
        CameraStatusKind.outOfService,
      );
      expect(cameraStatusKindFromWire('gone'), CameraStatusKind.removed);
      expect(
        cameraStatusKindFromWire('new_camera'),
        CameraStatusKind.newlyReported,
      );
      expect(cameraStatusKindFromWire('purple'), CameraStatusKind.unknown);
      expect(cameraStatusKindFromWire(null), CameraStatusKind.unknown);
    });
  });

  group('getLiveConditions client', () {
    test('sends camera ids only and parses the payload', () async {
      Uri? seen;
      final client = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient((req) async {
          seen = req.url;
          return http.Response(jsonEncode(_conditionsJson()), 200);
        }),
      );
      final c = await client.getLiveConditions(cameraIds: ['1', '2']);
      expect(seen!.path, '/live/conditions');
      expect(seen!.queryParameters['camera_ids'], '1,2');
      expect(seen!.queryParameters.containsKey('lat'), isFalse);
      expect(c.available, isTrue);
    });

    test('404/501 degrade to unavailable, never throw', () async {
      for (final status in [404, 405, 501]) {
        final client = RedunatorApiClient(
          baseUrl: 'http://example.invalid',
          httpClient: MockClient(
            (req) async => http.Response('{"error":"not_found"}', status),
          ),
        );
        final c = await client.getLiveConditions(cameraIds: ['1']);
        expect(c.available, isFalse, reason: 'status $status');
      }
    });

    test('500 still throws so callers can say could-not-load', () async {
      final client = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient(
          (req) async => http.Response('{"error":"boom"}', 500),
        ),
      );
      expect(() => client.getLiveConditions(), throwsA(isA<ApiException>()));
    });
  });

  group('reportCamera client', () {
    test('structured endpoint, privacy-safe body', () async {
      Map<String, dynamic>? body;
      final client = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient((req) async {
          expect(req.url.path, '/live/cameras/reports');
          body = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response('{"id": 42}', 201);
        }),
      );
      final result = await client.reportCamera(
        reportType: CameraStatusKind.flashing,
        cameraId: '1',
        intersection: 'STATE AND 79TH',
        cameraLatitude: 41.751,
        cameraLongitude: -87.624,
      );
      expect(result.id, 42);
      expect(result.viaFallback, isFalse);
      expect(body!['report_type'], 'flashing');
      expect(body!['camera_id'], '1');
      expect(body!['observed_at'], isA<String>());
      expect(DateTime.tryParse(body!['observed_at'] as String), isNotNull);
      // No driver identity/location fields beyond the public
      // camera point.
      expect(body!.keys, {
        'camera_id',
        'report_type',
        'observed_at',
        'intersection',
        'lat',
        'lon',
      });
    });

    test('falls back to /user_report note when endpoint absent', () async {
      final paths = <String>[];
      Map<String, dynamic>? fallbackBody;
      final client = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient((req) async {
          paths.add(req.url.path);
          if (req.url.path == '/live/cameras/reports') {
            return http.Response('{"error":"not_found"}', 404);
          }
          fallbackBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'id': 7,
              'created_at': '2026-12-28T12:00:00',
              'camera_id': '1',
              'latitude': 41.751,
              'longitude': -87.624,
              'note': fallbackBody!['note'],
            }),
            201,
          );
        }),
      );
      final result = await client.reportCamera(
        reportType: CameraStatusKind.outOfService,
        cameraId: '1',
        intersection: 'STATE AND 79TH',
        cameraLatitude: 41.751,
        cameraLongitude: -87.624,
      );
      expect(paths, ['/live/cameras/reports', '/user_report']);
      expect(result.viaFallback, isTrue);
      expect(result.id, 7);
      expect(fallbackBody!['note'], 'camera_report:out at STATE AND 79TH');
    });

    test('new camera report carries intersection text only', () async {
      Map<String, dynamic>? body;
      final client = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient((req) async {
          body = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response('{"id": 9}', 201);
        }),
      );
      await client.reportCamera(
        reportType: CameraStatusKind.newlyReported,
        intersection: 'Cicero and 55th',
      );
      expect(body!.keys, {'report_type', 'observed_at', 'intersection'});
      expect(body!['report_type'], 'new');
      expect(body!['intersection'], 'Cicero and 55th');
    });
  });
  group('getCameraStatuses client', () {
    test('parses wrapped list from /live/cameras/status', () async {
      Uri? seen;
      final client = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient((req) async {
          seen = req.url;
          return http.Response(
            jsonEncode({
              'cameras': [
                {'camera_id': '1', 'status': 'flashing'},
                {'camera_id': '2', 'status': 'out'},
              ],
            }),
            200,
          );
        }),
      );
      final statuses = await client.getCameraStatuses(cameraIds: ['1', '2']);
      expect(seen!.path, '/live/cameras/status');
      expect(seen!.queryParameters['camera_ids'], '1,2');
      expect(statuses.map((s) => s.kind), [
        CameraStatusKind.flashing,
        CameraStatusKind.outOfService,
      ]);
    });

    test('bare list and map shapes parse; 404 returns empty', () async {
      final bare = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient(
          (req) async => http.Response(
            jsonEncode([
              {'camera_id': '9', 'status': 'removed'},
            ]),
            200,
          ),
        ),
      );
      expect(
        (await bare.getCameraStatuses()).single.kind,
        CameraStatusKind.removed,
      );
      final absent = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient(
          (req) async => http.Response('{"error":"not_found"}', 404),
        ),
      );
      expect(await absent.getCameraStatuses(), isEmpty);
    });

    test('conditions merge status endpoint when cameras absent', () async {
      final paths = <String>[];
      final client = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient((req) async {
          paths.add(req.url.path);
          if (req.url.path == '/live/conditions') {
            return http.Response(
              jsonEncode({
                'weather': {'summary': 'clear'},
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'cameras': [
                {
                  'camera_id': '1',
                  'intersection': 'STATE AND 79TH',
                  'status': 'flashing',
                },
              ],
            }),
            200,
          );
        }),
      );
      final c = await client.getLiveConditions(cameraIds: ['1']);
      expect(paths, ['/live/conditions', '/live/cameras/status']);
      expect(c.available, isTrue);
      expect(c.statusFor('1')!.kind, CameraStatusKind.flashing);
      expect(c.weather.summary, 'clear');
    });
    test('GET reports parses report_type + observed_at', () async {
      final client = RedunatorApiClient(
        baseUrl: 'http://example.invalid',
        httpClient: MockClient((req) async {
          expect(req.url.path, '/live/cameras/reports');
          return http.Response(
            jsonEncode({
              'reports': [
                {
                  'camera_id': '1',
                  'report_type': 'flashing',
                  'observed_at': '2026-12-28T12:00:00Z',
                },
              ],
            }),
            200,
          );
        }),
      );
      final reports = await client.getCameraReports();
      expect(reports.single.kind, CameraStatusKind.flashing);
      expect(reports.single.reportedAt, '2026-12-28T12:00:00Z');
    });
  });
}
