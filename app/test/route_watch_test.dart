// Route watch: schedule/due math, persistence, assessment
// (HIGH increase, spike, conditions), checker dedupe, and the
// background run delivering one notification with the safer
// offer — including without Pro, since the driver enabled it.
import 'dart:convert';

import 'package:flutter/material.dart'; // ignore: deprecated_member_use
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:redunator/api/client.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/services/background_alerts.dart';
import 'package:redunator/services/local_notifications.dart';
import 'package:redunator/services/route_watch_service.dart';
import 'package:redunator/screens/saved_screen.dart';
import 'package:redunator/services/saved_route_service.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:redunator/services/settings_service.dart';
import 'package:redunator/services/sound_service.dart';
import 'package:redunator/services/subscription_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

SavedRoute _route() => const SavedRoute(
  id: 'route_work',
  name: 'Work',
  destinationLabel: 'Chicago Heights',
  originLabel: 'near STATE AND 79TH',
  destinationLat: 41.506,
  destinationLng: -87.635,
  originLat: 41.751,
  originLng: -87.624,
  distanceM: 30000,
  durationS: 2400,
  source: 'OSRM',
  cameras: [
    SavedRouteCamera(
      cameraId: '1',
      name: 'STATE AND 79TH',
      band: 'MEDIUM',
      score: 0.2,
    ),
    SavedRouteCamera(
      cameraId: '2',
      name: 'HALSTED AND 95TH',
      band: 'LOW',
      score: 0.1,
    ),
  ],
  createdAtIso: '2026-12-27T12:00:00Z',
);

Prediction _pred(String id, double daily, String level) => Prediction(
  cameraId: id,
  intersection: id == '1' ? 'STATE AND 79TH' : 'HALSTED AND 95TH',
  latitude: null,
  longitude: null,
  date: '2026-12-28',
  timestamp: null,
  dailyPrediction: daily,
  dailySource: 'model',
  riskScore: daily / 35,
  riskLevel: level,
  confidence: 0.8,
  reasons: const [],
  hourly: const [],
  hourlyEstimateNote: '',
  hourlyMethod: 'model',
  hourlySum: 0,
  reconciliationError: 0,
  modelVersion: 2,
  nearestDistanceM: null,
);

Map<String, dynamic> _predJson(String id, double daily, String level) => {
  'camera_id': id,
  'intersection': id == '1' ? 'STATE AND 79TH' : 'HALSTED AND 95TH',
  'date': '2026-12-28',
  'daily_prediction': daily,
  'daily_source': 'model',
  'risk_score': daily / 35,
  'risk_level': level,
  'confidence': 0.8,
  'reasons': [],
  'hourly': [],
  'hourly_estimate_note': '',
  'hourly_method': 'model',
  'hourly_sum': 0,
  'reconciliation_error': 0,
};

/// Mock backend: batch predictions spike camera 1 to HIGH;
/// conditions report it flashing + school zones active.
RedunatorApiClient _mockClient() => RedunatorApiClient(
  baseUrl: 'http://example.invalid',
  httpClient: MockClient((req) async {
    if (req.url.path == '/predict_risk/batch') {
      return http.Response(
        jsonEncode({
          'results': [_predJson('1', 21, 'HIGH'), _predJson('2', 2, 'LOW')],
          'count': 2,
          'errors': 0,
        }),
        200,
      );
    }
    if (req.url.path == '/live/conditions') {
      return http.Response(
        jsonEncode({
          'school_zone': {'active': true},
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
    }
    return http.Response('{"error":"not_found"}', 404);
  }),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('schedule math', () {
    // Monday 2026-12-28.
    final monday = DateTime(2026, 12, 28);
    test('due inside lead window, not before, grace after', () {
      const watch = RouteWatch(
        routeId: 'r',
        departureHour: 7,
        weekdays: {1, 2, 3, 4, 5},
        leadMinutes: 30,
      );
      expect(routeWatchIsDue(watch, DateTime(2026, 12, 28, 6, 29)), isFalse);
      expect(routeWatchIsDue(watch, DateTime(2026, 12, 28, 6, 30)), isTrue);
      expect(routeWatchIsDue(watch, DateTime(2026, 12, 28, 7, 20)), isTrue);
      expect(routeWatchIsDue(watch, DateTime(2026, 12, 28, 7, 31)), isFalse);
      // Saturday is not a watch day.
      expect(routeWatchIsDue(watch, DateTime(2027, 1, 2, 6, 45)), isFalse);
      expect(monday.weekday, 1);
    });

    test('checked instance is not due again; next departure rolls', () {
      final watch = RouteWatch(
        routeId: 'r',
        departureHour: 7,
        weekdays: const {1, 2, 3, 4, 5},
        lastCheckedKey: routeWatchInstanceKey(DateTime(2026, 12, 28, 7)),
      );
      expect(routeWatchIsDue(watch, DateTime(2026, 12, 28, 6, 45)), isFalse);
      expect(
        routeWatchNextDeparture(watch, DateTime(2026, 12, 28, 8)),
        DateTime(2026, 12, 29, 7),
      );
      // Friday evening -> Monday.
      expect(
        routeWatchNextDeparture(watch, DateTime(2027, 1, 1, 18)),
        DateTime(2027, 1, 4, 7),
      );
    });

    test('labels read plainly', () {
      const watch = RouteWatch(routeId: 'r', departureHour: 7);
      expect(watch.scheduleLabel, '7:00 AM, weekdays');
      expect(RouteWatch.weekdaysLabel({6, 7}), 'weekends');
      expect(RouteWatch.weekdaysLabel({1, 3, 5}), 'Mon, Wed, Fri');
    });
  });

  group('persistence', () {
    test('set/load/remove/transfer round-trip', () async {
      SharedPreferences.setMockInitialValues({});
      final service = RouteWatchService();
      await service.load();
      await service.setWatch(
        const RouteWatch(routeId: 'a', departureHour: 6, departureMinute: 30),
      );
      final reloaded = RouteWatchService();
      await reloaded.load();
      expect(reloaded.watchFor('a')!.departureHour, 6);
      expect(reloaded.watchFor('a')!.departureMinute, 30);

      await reloaded.transferWatch('a', 'b');
      expect(reloaded.watchFor('a'), isNull);
      expect(reloaded.watchFor('b')!.departureHour, 6);

      expect(await reloaded.removeWatch('b'), isTrue);
      expect(reloaded.watches, isEmpty);
    });

    test('corrupt persisted data reads as empty', () async {
      SharedPreferences.setMockInitialValues({
        RouteWatchService.prefsKey: 'not json',
      });
      final prefs = await SharedPreferences.getInstance();
      expect(RouteWatchService.readPersisted(prefs), isEmpty);
      expect(RouteWatchService.hasEnabledWatch(prefs), isFalse);
    });
  });

  group('assessment', () {
    test('HIGH increase + spike + conditions all warn', () {
      final assessment = assessRouteWatch(
        route: _route(),
        departure: DateTime(2026, 12, 28, 7),
        predictions: {'1': _pred('1', 21, 'HIGH'), '2': _pred('2', 2, 'LOW')},
        conditions: LiveConditions.fromJson({
          'school_zone': {'active': true},
          'weather': {'snowfall_cm': 1.2, 'summary': 'snow'},
          'traffic': {'level': 'heavy'},
          'cameras': [
            {
              'camera_id': '1',
              'intersection': 'STATE AND 79TH',
              'status': 'flashing',
            },
          ],
        }),
        saferComparison: 'Safer route exists: 1 fewer high-risk camera.',
      );
      expect(assessment.shouldAlert, isTrue);
      expect(assessment.highCount, 1);
      expect(assessment.baselineHighCount, 0);
      final body = assessment.body;
      expect(body, contains('now has 1 high-risk camera'));
      expect(body, contains('newly high: STATE AND 79TH'));
      expect(body, contains('spiking'));
      expect(body, contains('reported flashing'));
      expect(body, contains('School zones are active'));
      expect(body, contains('Weather warning'));
      expect(body, contains('Traffic warning'));
      // Safer offer by tap and voice, never a silent swap.
      expect(body, contains('Safer route exists'));
      expect(body, contains('say "safer route for my Work route"'));
    });

    test('clear route stays silent; unavailable conditions add nothing', () {
      final assessment = assessRouteWatch(
        route: _route(),
        departure: DateTime(2026, 12, 28, 7),
        predictions: {'1': _pred('1', 6, 'MEDIUM'), '2': _pred('2', 3, 'LOW')},
        conditions: LiveConditions.unavailable(),
      );
      expect(assessment.shouldAlert, isFalse);
      expect(assessment.summary, contains('Clear at last check'));
    });
  });

  group('checker', () {
    Future<void> seed({required DateTime departure}) async {
      SharedPreferences.setMockInitialValues({
        SavedRouteService.prefsKey: jsonEncode([_route().toJson()]),
        RouteWatchService.prefsKey: jsonEncode([
          RouteWatch(
            routeId: 'route_work',
            departureHour: departure.hour,
            departureMinute: departure.minute,
            weekdays: const {1, 2, 3, 4, 5, 6, 7},
            leadMinutes: 30,
          ).toJson(),
        ]),
      });
    }

    test('due check alerts once per departure, then dedupes', () async {
      final now = DateTime(2026, 12, 28, 6, 45);
      await seed(departure: DateTime(2026, 12, 28, 7));
      final alerts = <RouteWatchAssessment>[];
      final checker = RouteWatchChecker(
        client: _mockClient(),
        now: () => now,
        saferComparison: (_) async =>
            'Safer route exists: 1 fewer high-risk camera.',
      );
      final first = await checker.runDueChecks(
        onAlert: (a) async => alerts.add(a),
      );
      expect(first, hasLength(1));
      expect(alerts, hasLength(1));
      expect(alerts.single.body, contains('Safer route exists'));

      final second = await checker.runDueChecks(
        onAlert: (a) async => alerts.add(a),
      );
      expect(second, isEmpty);
      expect(alerts, hasLength(1));

      final prefs = await SharedPreferences.getInstance();
      final watch = RouteWatchService.readPersisted(prefs).single;
      expect(watch.lastSummary, contains('high-risk'));
      expect(watch.lastAlertedKey, isNotNull);
    });

    test('not due outside the lead window: no network, no alert', () async {
      await seed(departure: DateTime(2026, 12, 28, 7));
      var calls = 0;
      final checker = RouteWatchChecker(
        client: RedunatorApiClient(
          baseUrl: 'http://example.invalid',
          httpClient: MockClient((req) async {
            calls++;
            return http.Response('{}', 200);
          }),
        ),
        now: () => DateTime(2026, 12, 28, 5),
      );
      final result = await checker.runDueChecks(onAlert: (_) async {});
      expect(result, isEmpty);
      expect(calls, 0);
    });
  });

  group('background run', () {
    test('route watch alerts without Pro; digest stays gated', () async {
      final now = DateTime.now();
      final departure = now.add(const Duration(minutes: 10));
      SharedPreferences.setMockInitialValues({
        SavedRouteService.prefsKey: jsonEncode([_route().toJson()]),
        RouteWatchService.prefsKey: jsonEncode([
          RouteWatch(
            routeId: 'route_work',
            departureHour: departure.hour,
            departureMinute: departure.minute,
            weekdays: const {1, 2, 3, 4, 5, 6, 7},
            leadMinutes: 30,
          ).toJson(),
        ]),
        // No subscription tier: free user with a route watch.
      });
      final gateway = _FakeGateway();
      final service = BackgroundAlertsService(
        scheduler: _FakeScheduler(),
        notifications: gateway,
        clientFactory: ({required baseUrl}) => _mockClient(),
      );
      await service.runBackgroundCheck(now: now);
      expect(gateway.routeWatchAlerts, hasLength(1));
      expect(gateway.routeWatchAlerts.single['title'], 'Route watch: Work');
      expect(
        gateway.routeWatchAlerts.single['body'],
        contains('safer route for my Work route'),
      );
      // No Pro digest scheduling happened (unless the build-time
      // test-tier override makes this run Pro).
      const testTier = String.fromEnvironment(
        'REDUNATOR_TEST_TIER',
        defaultValue: 'none',
      );
      if (testTier == 'none') {
        expect(gateway.scheduledDigests, isEmpty);
      }
    });

    test('sync registers the task for a watch alone', () async {
      SharedPreferences.setMockInitialValues({
        RouteWatchService.prefsKey: jsonEncode([
          const RouteWatch(routeId: 'route_work', departureHour: 7).toJson(),
        ]),
      });
      final scheduler = _FakeScheduler();
      final service = BackgroundAlertsService(
        scheduler: scheduler,
        notifications: _FakeGateway(),
      );
      await service.syncWithPro(isPro: false, enabled: false);
      expect(scheduler.registerCalls, 1);
      expect(scheduler.cancelCalls, 0);
    });
  });

  group('saved screen route watch UI', () {
    testWidgets('watch summary, conditions merge, editor dialog', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({
        SavedRouteService.prefsKey: jsonEncode([_route().toJson()]),
        RouteWatchService.prefsKey: jsonEncode([
          const RouteWatch(
            routeId: 'route_work',
            departureHour: 7,
            weekdays: {1, 2, 3, 4, 5},
            leadMinutes: 30,
            lastSummary: 'Clear at last check: 0 high-risk cameras.',
          ).toJson(),
        ]),
      });
      final savedRoutes = SavedRouteService();
      await savedRoutes.load();
      final routeWatch = RouteWatchService();
      await routeWatch.load();
      final saved = SavedService();
      await saved.load();
      var changed = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SavedScreen(
              client: _mockClient(),
              settings: AppSettings.withValues(),
              sound: SoundService(),
              subscription: SubscriptionService(),
              saved: saved,
              savedRoutes: savedRoutes,
              routeWatch: routeWatch,
              onRouteWatchChanged: () => changed++,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Work'), findsOneWidget);
      expect(
        find.textContaining('Watching: leave 7:00 AM, weekdays'),
        findsOneWidget,
      );
      expect(find.textContaining('Clear at last check'), findsOneWidget);
      expect(find.textContaining('Live conditions:'), findsOneWidget);
      expect(find.textContaining('(flashing)'), findsWidgets);
      expect(find.text('Set departure time for Work'), findsOneWidget);
      expect(find.text('Set departure days for Work'), findsOneWidget);
      expect(find.text('Check safer route'), findsOneWidget);
      expect(find.text('Report a new camera'), findsOneWidget);

      await tester.ensureVisible(find.text('Set departure days for Work'));
      await tester.tap(find.text('Set departure days for Work'));
      await tester.pumpAndSettle();
      expect(find.text('Departure schedule for Work'), findsOneWidget);
      expect(find.textContaining('Set departure time:'), findsOneWidget);
      expect(find.text('Set departure days'), findsOneWidget);
      expect(find.text('Stop watching'), findsOneWidget);
      await tester.tap(find.text('Sat'));
      await tester.pump();
      await tester.tap(find.text('Save departure schedule'));
      await tester.pumpAndSettle();
      expect(changed, 1);
      expect(routeWatch.watchFor('route_work')!.departureHour, 7);
      expect(routeWatch.watchFor('route_work')!.weekdays, contains(6));
      expect(find.textContaining('Departure schedule saved for Work'), findsOneWidget);
    });
  });
}

class _FakeScheduler implements BackgroundTaskScheduler {
  int registerCalls = 0;
  int cancelCalls = 0;

  @override
  Future<void> registerPeriodic() async => registerCalls++;

  @override
  Future<void> cancel() async => cancelCalls++;
}

class _FakeGateway implements NotificationGateway, RouteWatchNotifier {
  final List<Map<String, Object?>> routeWatchAlerts = [];
  final List<Map<String, Object?>> scheduledDigests = [];

  @override
  Future<void> showRouteWatchAlert({
    required String routeId,
    required String title,
    required String body,
  }) async {
    routeWatchAlerts.add({'routeId': routeId, 'title': title, 'body': body});
  }

  @override
  Future<void> showBackgroundAlert({
    required String cameraId,
    required String intersection,
    required double distanceM,
    required String band,
    required double dailyPrediction,
  }) async {}

  @override
  Future<void> showNow({
    required String title,
    required String body,
    bool hasSpike = false,
    bool weekly = false,
  }) async {}

  @override
  Future<void> showWeeklyNow({
    required String title,
    required String body,
  }) async {}

  @override
  Future<void> scheduleDailyDigest({
    required String title,
    required String body,
    required int hour,
    int minute = 0,
    bool hasSpike = false,
  }) async {
    scheduledDigests.add({'title': title});
  }

  @override
  Future<void> cancelDigest() async {}

  @override
  Future<void> showAreaAlert({
    required String areaId,
    required String areaName,
    required String body,
  }) async {}

  @override
  Future<void> scheduleWeeklyDigest({
    required String title,
    required String body,
    required int weekday,
    required int hour,
    int minute = 0,
  }) async {}

  @override
  Future<void> cancelWeeklyDigest() async {}

  @override
  Future<bool> requestNotificationPermission() async => true;

  @override
  Future<bool> canScheduleExactAlarms() async => true;

  @override
  Future<List<PendingNotificationSummary>> pendingDigestNotifications() async =>
      const [];

  @override
  Future<bool> isDigestNotificationActive() async => false;

  @override
  Future<bool> isWeeklyDigestNotificationActive() async => false;

  @override
  Future<void> requestExactAlarmsPermission() async {}
}
