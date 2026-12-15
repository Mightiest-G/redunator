// Unit tests for native geofencing (OS region monitoring): the pure
// region builder, the registration sync path (fake gateway + fake
// permission check), the MethodChannel gateway (method names and
// payload shape), and the BackgroundAlertsService wiring that drives
// the sync from syncWithPro. No device needed: the platform channel
// is mocked and the native side is never called. On-device behavior
// (registration, ENTER delivery, the WorkManager trigger) is
// unverified — see the checklist in GeofenceBroadcastReceiver.kt.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:redunator/services/area_watch_service.dart';
import 'package:redunator/services/background_alerts.dart';
import 'package:redunator/services/geofence_service.dart';
import 'package:redunator/services/local_notifications.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

SavedIntersection _saved(
  String cameraId, {
  double? latitude = 41.94,
  double? longitude = -87.64,
}) => SavedIntersection(
  cameraId: cameraId,
  intersection: 'INTERSECTION $cameraId',
  latitude: latitude,
  longitude: longitude,
);

WatchArea _area(
  String id, {
  double latitude = 41.95,
  double longitude = -87.65,
  double radiusM = 1000,
}) => WatchArea(
  id: id,
  name: 'Area $id',
  latitude: latitude,
  longitude: longitude,
  radiusM: radiusM,
);

class _FakeGateway implements GeofenceGateway {
  bool available = true;
  Exception? throwOnRegister;
  Exception? throwOnRemoveAll;
  List<GeofenceRegion> registered = [];
  List<List<String>> removed = [];
  int removeAllCalls = 0;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<void> registerGeofences(List<GeofenceRegion> regions) async {
    if (throwOnRegister != null) throw throwOnRegister!;
    registered = List.of(regions);
  }

  @override
  Future<void> removeGeofences(List<String> ids) async {
    removed.add(List.of(ids));
  }

  @override
  Future<void> removeAllGeofences() async {
    if (throwOnRemoveAll != null) throw throwOnRemoveAll!;
    removeAllCalls++;
  }

  String rawTriggerLog = '';
  int clearTriggerLogCalls = 0;

  @override
  Future<String> triggerLog() async => rawTriggerLog;

  @override
  Future<void> clearTriggerLog() async {
    clearTriggerLogCalls++;
    rawTriggerLog = '';
  }
}

class _ChannelRecorder {
  final List<MethodCall> calls = [];
  bool available = true;

  Future<dynamic> handler(MethodCall call) async {
    calls.add(call);
    if (call.method == 'isGeofencingAvailable') return available;
    return null;
  }
}

class _FakeScheduler implements BackgroundTaskScheduler {
  int registerCalls = 0;
  int cancelCalls = 0;

  @override
  Future<void> registerPeriodic() async {
    registerCalls++;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
  }
}

class _FakeNotifications implements NotificationGateway {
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
  Future<void> scheduleDailyDigest({
    required String title,
    required String body,
    required int hour,
    int minute = 0,
    bool hasSpike = false,
  }) async {}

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
  Future<bool> canScheduleExactAlarms() async => false;

  @override
  Future<List<PendingNotificationSummary>> pendingDigestNotifications() async =>
      [];

  @override
  Future<void> requestExactAlarmsPermission() async {}

  @override
  Future<void> showWeeklyNow({
    required String title,
    required String body,
  }) async {}

  @override
  Future<bool> isDigestNotificationActive() async => false;

  @override
  Future<bool> isWeeklyDigestNotificationActive() async => false;
}

GeofenceService _service({
  required _FakeGateway gateway,
  LocationPermission permission = LocationPermission.always,
}) => GeofenceService(
  gateway: gateway,
  permissionCheck: () async => permission,
);

Future<GeofenceSyncOutcome> _sync(
  GeofenceService svc, {
  bool enabled = true,
  bool isPro = true,
  bool isExclusive = false,
  List<SavedIntersection> saved = const [],
  List<WatchArea> areas = const [],
  double alertDistanceM = 250,
}) => svc.sync(
  enabled: enabled,
  isPro: isPro,
  isExclusive: isExclusive,
  saved: saved,
  areas: areas,
  alertDistanceM: alertDistanceM,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('buildGeofenceRegions', () {
    test('one region per saved camera, radius = alert distance', () {
      final regions = buildGeofenceRegions(
        saved: [_saved('1413'), _saved('2251')],
        areas: const [],
        alertDistanceM: 250,
        isExclusive: false,
      );
      expect(regions.length, 2);
      expect(regions[0].id, 'saved:1413');
      expect(regions[0].radiusM, 250);
      expect(regions[0].kind, GeofenceRegionKind.savedCamera);
      expect(regions[1].id, 'saved:2251');
    });

    test('saved cameras without coordinates are skipped', () {
      final regions = buildGeofenceRegions(
        saved: [_saved('1413', latitude: null, longitude: null)],
        areas: const [],
        alertDistanceM: 250,
        isExclusive: false,
      );
      expect(regions, isEmpty);
    });

    test('radius is clamped to the 100 m minimum', () {
      final regions = buildGeofenceRegions(
        saved: [_saved('1413')],
        areas: const [],
        alertDistanceM: 50,
        isExclusive: false,
      );
      expect(regions.single.radiusM, 100);
    });

    test('watch areas are excluded unless Exclusive', () {
      final areas = [_area('a1')];
      final free = buildGeofenceRegions(
        saved: const [],
        areas: areas,
        alertDistanceM: 250,
        isExclusive: false,
      );
      expect(free, isEmpty);
      final exclusive = buildGeofenceRegions(
        saved: const [],
        areas: areas,
        alertDistanceM: 250,
        isExclusive: true,
      );
      expect(exclusive.length, 1);
      expect(exclusive.single.id, 'area:a1');
      expect(exclusive.single.radiusM, 1000);
      expect(exclusive.single.kind, GeofenceRegionKind.watchArea);
    });

    test('capped at 100 geofences, saved first', () {
      final saved = List.generate(101, (i) => _saved('cam$i'));
      final regions = buildGeofenceRegions(
        saved: saved,
        areas: [_area('a1')],
        alertDistanceM: 250,
        isExclusive: true,
      );
      expect(regions.length, 100);
      expect(regions.every((r) => r.kind == GeofenceRegionKind.savedCamera), isTrue);
    });
  });

  group('GeofenceService.sync', () {
    test('registers regions and persists the synced ids', () async {
      final gateway = _FakeGateway();
      final outcome = await _sync(
        _service(gateway: gateway),
        saved: [_saved('1413')],
        areas: [_area('a1')],
        isExclusive: true,
      );
      expect(outcome.active, isTrue);
      expect(outcome.availability, GeofenceAvailability.available);
      expect(outcome.regionCount, 2);
      expect(gateway.registered.map((r) => r.id), ['saved:1413', 'area:a1']);
      final prefs = await SharedPreferences.getInstance();
      expect(
        jsonDecode(prefs.getString(kGeofenceSyncedIdsKey)!),
        ['saved:1413', 'area:a1'],
      );
    });

    test('permission denied: nothing registered, polling fallback', () async {
      final gateway = _FakeGateway();
      final outcome = await _sync(
        _service(gateway: gateway, permission: LocationPermission.denied),
        saved: [_saved('1413')],
      );
      expect(outcome.active, isFalse);
      expect(outcome.availability, GeofenceAvailability.permissionDenied);
      expect(gateway.registered, isEmpty);
    });

    test('whileInUse is not enough for background delivery', () async {
      final gateway = _FakeGateway();
      final outcome = await _sync(
        _service(gateway: gateway, permission: LocationPermission.whileInUse),
        saved: [_saved('1413')],
      );
      expect(outcome.active, isFalse);
      expect(outcome.availability, GeofenceAvailability.permissionDenied);
      expect(gateway.registered, isEmpty);
    });

    test('no Play Services: nothing registered', () async {
      final gateway = _FakeGateway()..available = false;
      final outcome = await _sync(
        _service(gateway: gateway),
        saved: [_saved('1413')],
      );
      expect(outcome.active, isFalse);
      expect(outcome.availability, GeofenceAvailability.unavailable);
      expect(gateway.registered, isEmpty);
    });

    test('toggle off removes all geofences and forgets the ids', () async {
      SharedPreferences.setMockInitialValues({
        kGeofenceSyncedIdsKey: jsonEncode(['saved:1413']),
      });
      final gateway = _FakeGateway();
      final outcome = await _sync(
        _service(gateway: gateway),
        enabled: false,
        saved: [_saved('1413')],
      );
      expect(outcome.active, isFalse);
      expect(gateway.removeAllCalls, 1);
      expect(gateway.registered, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kGeofenceSyncedIdsKey), isNull);
    });

    test('not Pro removes all geofences', () async {
      final gateway = _FakeGateway();
      final outcome = await _sync(
        _service(gateway: gateway),
        isPro: false,
        saved: [_saved('1413')],
      );
      expect(outcome.active, isFalse);
      expect(gateway.removeAllCalls, 1);
    });

    test('stale regions are removed, current set is registered', () async {
      SharedPreferences.setMockInitialValues({
        kGeofenceSyncedIdsKey: jsonEncode(['saved:1413', 'saved:9999']),
      });
      final gateway = _FakeGateway();
      final outcome = await _sync(
        _service(gateway: gateway),
        saved: [_saved('1413'), _saved('2251')],
      );
      expect(outcome.active, isTrue);
      expect(gateway.removed, [
        ['saved:9999'],
      ]);
      expect(gateway.registered.map((r) => r.id), ['saved:1413', 'saved:2251']);
    });

    test('registration failure is swallowed: inactive, no throw', () async {
      final gateway = _FakeGateway()
        ..throwOnRegister = PlatformException(code: 'GEOFENCE_ADD_FAILED');
      final outcome = await _sync(
        _service(gateway: gateway),
        saved: [_saved('1413')],
      );
      expect(outcome.active, isFalse);
      expect(outcome.availability, GeofenceAvailability.available);
    });

    test('no pinned regions: nothing registered, inactive', () async {
      final gateway = _FakeGateway();
      final outcome = await _sync(_service(gateway: gateway));
      expect(outcome.active, isFalse);
      expect(outcome.regionCount, 0);
      expect(gateway.registered, isEmpty);
    });
  });

  group('MethodChannelGeofenceGateway', () {
    late _ChannelRecorder recorder;

    setUp(() {
      recorder = _ChannelRecorder();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel(kGeofenceChannelName),
            recorder.handler,
          );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel(kGeofenceChannelName),
            null,
          );
    });

    test('isAvailable forwards the native boolean', () async {
      final gateway = MethodChannelGeofenceGateway();
      expect(await gateway.isAvailable(), isTrue);
      recorder.available = false;
      expect(await gateway.isAvailable(), isFalse);
      expect(recorder.calls.length, 2);
      expect(
        recorder.calls.every((c) => c.method == 'isGeofencingAvailable'),
        isTrue,
      );
    });

    test('registerGeofences sends the region payload', () async {
      final gateway = MethodChannelGeofenceGateway();
      await gateway.registerGeofences([
        GeofenceRegion(
          id: 'saved:1413',
          latitude: 41.94,
          longitude: -87.64,
          radiusM: 250,
          kind: GeofenceRegionKind.savedCamera,
          label: 'LAKE SHORE DR AND BELMONT',
        ),
      ]);
      final call = recorder.calls.single;
      expect(call.method, 'registerGeofences');
      final regions = call.arguments['regions'] as List;
      expect(regions.length, 1);
      final region = regions.single as Map;
      expect(region['id'], 'saved:1413');
      expect(region['latitude'], 41.94);
      expect(region['longitude'], -87.64);
      expect(region['radius_m'], 250);
      expect(region['kind'], 'savedCamera');
    });

    test('removeGeofences / removeAllGeofences send the right calls', () async {
      final gateway = MethodChannelGeofenceGateway();
      await gateway.removeGeofences(['saved:1413']);
      await gateway.removeAllGeofences();
      expect(recorder.calls[0].method, 'removeGeofences');
      expect(recorder.calls[0].arguments['ids'], ['saved:1413']);
      expect(recorder.calls[1].method, 'removeAllGeofences');
    });
  });

  group('BackgroundAlertsService geofence wiring', () {
    test('syncWithPro registers the poll task AND the geofences', () async {
      SharedPreferences.setMockInitialValues({
        'is_pro': true,
        'pro_alert_distance_m': 500.0,
        'saved_intersections': jsonEncode([
          _saved('1413').toJson(),
          _saved('2251').toJson(),
        ]),
      });
      final gateway = _FakeGateway();
      final scheduler = _FakeScheduler();
      final svc = BackgroundAlertsService(
        scheduler: scheduler,
        notifications: _FakeNotifications(),
        geofenceService: _service(gateway: gateway),
      );
      await svc.syncWithPro(isPro: true, enabled: true);
      expect(scheduler.registerCalls, 1);
      expect(gateway.registered.map((r) => r.id), ['saved:1413', 'saved:2251']);
      expect(gateway.registered.first.radiusM, 500);
    });

    test('syncWithPro when not Pro cancels the task and clears geofences', () async {
      SharedPreferences.setMockInitialValues({'is_pro': false});
      final gateway = _FakeGateway();
      final scheduler = _FakeScheduler();
      final svc = BackgroundAlertsService(
        scheduler: scheduler,
        notifications: _FakeNotifications(),
        geofenceService: _service(gateway: gateway),
      );
      await svc.syncWithPro(isPro: false, enabled: true);
      expect(scheduler.cancelCalls, 1);
      expect(gateway.removeAllCalls, 1);
    });

    test('no GeofenceService injected: poll works, geofence outcome inactive', () async {
      final svc = BackgroundAlertsService(
        scheduler: _FakeScheduler(),
        notifications: _FakeNotifications(),
      );
      final outcome = await svc.syncGeofences(isPro: true, enabled: true);
      expect(outcome.active, isFalse);
      expect(outcome.regionCount, 0);
    });
  });
  group('trigger log (test prep)', () {
    test('parseGeofenceTriggerLog: newest first, malformed skipped', () {
      final raw = [
        '1767225600000|enter|saved:1413',
        'garbage line',
        '1767229200000|error|code 1000',
        '1767232800000|enter|test:here,area:home',
        '',
      ].join('\n');
      final entries = parseGeofenceTriggerLog(raw);
      expect(entries.length, 3);
      expect(entries.first.kind, 'enter');
      expect(entries.first.ids, ['test:here', 'area:home']);
      expect(entries[1].kind, 'error');
      expect(entries.last.ids, ['saved:1413']);
      expect(entries.first.label, contains('entered: test:here'));
    });

    test('registerTestGeofence registers test:here when available', () async {
      SharedPreferences.setMockInitialValues({});
      final gateway = _FakeGateway();
      final svc = GeofenceService(
        gateway: gateway,
        permissionCheck: () async => LocationPermission.always,
      );
      final ok = await svc.registerTestGeofence(
        latitude: 41.8781,
        longitude: -87.6298,
      );
      expect(ok, isTrue);
      expect(gateway.registered.single.id, 'test:here');
      expect(gateway.registered.single.radiusM, 150);
    });

    test('registerTestGeofence refuses without always-location', () async {
      SharedPreferences.setMockInitialValues({});
      final gateway = _FakeGateway();
      final svc = GeofenceService(
        gateway: gateway,
        permissionCheck: () async => LocationPermission.whileInUse,
      );
      expect(
        await svc.registerTestGeofence(latitude: 41.8781, longitude: -87.6298),
        isFalse,
      );
      expect(gateway.registered, isEmpty);
    });
  });

}
