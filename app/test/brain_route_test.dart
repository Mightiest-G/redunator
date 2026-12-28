// Route saving brain tests: validator, preview/confirm/save,
// check offline, rename/remove + undo.
import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/api/geocoding.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/api/routing.dart';
import 'package:redunator/services/area_watch_service.dart';
import 'package:redunator/services/brain_action.dart';
import 'package:redunator/services/brain_executor.dart';
import 'package:redunator/services/brain_planner.dart';
import 'package:redunator/services/saved_route_service.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

Intersection _cam(
  String id,
  String name,
  double lat,
  double lng, {
  String band = 'MEDIUM',
  double score = 0.5,
}) => Intersection(
  cameraId: id,
  intersection: name,
  latitude: lat,
  longitude: lng,
  typicalWeekdayPred: score * 35,
  typicalWeekendPred: 0,
  typicalWeekdayBand: band,
  typicalWeekendBand: band,
  typicalWeekdayScore: score,
  typicalWeekendScore: score,
  actualTestMean: null,
  camMeanPreTest: null,
);

final _cameras = [
  _cam('1', 'STATE AND 79TH', 41.751, -87.624, band: 'HIGH', score: 0.8),
  _cam('2', 'HALSTED AND 95TH', 41.722, -87.645),
  _cam('3', 'FAR AWAY AND NOWHERE', 42.10, -87.90),
];

class _Host implements BrainHost {
  final List<SavedRoute> routes = [];
  bool predictFails = false;
  String? geocodedPlace;
  ({double latitude, double longitude})? pos = (
    latitude: 41.750,
    longitude: -87.624,
  );

  @override
  Future<List<Intersection>> cameras() async => _cameras;
  @override
  Future<Prediction> predict(String cameraId) async {
    if (predictFails) throw StateError('offline');
    return Prediction(
      cameraId: cameraId,
      intersection: _cameras
          .firstWhere((c) => c.cameraId == cameraId)
          .intersection,
      latitude: null,
      longitude: null,
      date: '2026-12-27',
      timestamp: null,
      dailyPrediction: cameraId == '1' ? 26.7 : 5.0,
      dailySource: 'model',
      riskScore: 0.76,
      riskLevel: cameraId == '1' ? 'HIGH' : 'MEDIUM',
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
  }

  @override
  Future<({double latitude, double longitude})?> position() async => pos;
  @override
  List<SavedIntersection> saved() => const [];
  @override
  Future<void> saveCamera(Intersection camera) async {}
  @override
  Future<void> removeSavedCamera(String cameraId) async {}
  @override
  ({int hour, int minute}) digestTime() => (hour: 7, minute: 0);
  @override
  Future<void> setDigestTime(int hour, int minute) async {}
  @override
  List<WatchArea> watchAreas() => const [];
  @override
  Future<WatchArea> addWatchArea({
    required String name,
    required double latitude,
    required double longitude,
    required double radiusM,
  }) async =>
      WatchArea(id: 'a', name: name, latitude: latitude, longitude: longitude);
  @override
  Future<void> removeWatchArea(String id) async {}
  @override
  Future<int> scheduleOneOffAlert({
    required String cameraName,
    required DateTime when,
  }) async => 1;
  @override
  Future<void> cancelOneOffAlert(int notificationId) async {}
  @override
  Future<DepartureFactors> departureFactors(Intersection camera) async =>
      const DepartureFactors(available: false);
  @override
  Future<int> scheduleDepartureAlert({
    required String destinationName,
    required DateTime when,
  }) async => 2;
  @override
  Future<String> digestText() async => 'digest';
  @override
  void openTicketReport() {}
  @override
  List<SavedRoute> savedRoutes() => List.unmodifiable(routes);
  @override
  Future<SavedRoute> addSavedRoute(SavedRoute route) async {
    routes.add(route);
    return route;
  }

  @override
  Future<void> removeSavedRoute(String id) async =>
      routes.removeWhere((r) => r.id == id);
  @override
  Future<void> renameSavedRoute(String id, String name) async {
    final i = routes.indexWhere((r) => r.id == id);
    if (i >= 0) routes[i] = routes[i].copyWith(name: name);
  }

  @override
  Future<void> restoreSavedRoute(SavedRoute route) async => routes.add(route);
  @override
  Future<GeocodeResult> geocodePlace(String place) async {
    geocodedPlace = place;
    return const GeocodeResult(
      label: 'Chicago Heights, Cook County, Illinois',
      lat: 41.506,
      lng: -87.635,
      type: 'city',
    );
  }

  final Map<String, String> settings = {
    'theme': 'system',
    'map_mode': 'google',
    'brain_gpu': 'off',
    'brain_preset': 'gemini',
    'brain_model': 'gemini-3.5-flash-lite',
    'brain_base_url': 'https://example.invalid/v1',
  };
  @override
  Map<String, String> settingsSnapshot() => Map.of(settings);
  @override
  Future<String?> applySetting(String setting, String value) async {
    settings[setting] = value;
    if (setting == 'brain_preset') {
      settings['brain_base_url'] = 'https://api.openai.com/v1';
      settings['brain_model'] = 'gpt-4o-mini';
    }
    return null;
  }

  bool routesFail = false;
  bool withSaferAlternative = false;
  @override
  Future<RouteResult> routeBetween(LatLngPoint from, LatLngPoint to) async =>
      (await routesBetween(from, to)).first;
  @override
  Future<List<RouteResult>> routesBetween(
    LatLngPoint from,
    LatLngPoint to,
  ) async {
    if (routesFail) throw StateError('offline');
    return [
      RouteResult(
        points: const [
          LatLngPoint(41.751, -87.624),
          LatLngPoint(41.722, -87.645),
          LatLngPoint(41.506, -87.635),
        ],
        distanceM: 30000,
        durationS: 2400,
        source: 'OSRM',
      ),
      if (withSaferAlternative)
        // Far west: crosses no known cameras, 6 minutes longer.
        RouteResult(
          points: const [
            LatLngPoint(41.751, -87.80),
            LatLngPoint(41.60, -87.80),
            LatLngPoint(41.506, -87.635),
          ],
          distanceM: 34000,
          durationS: 2760,
          source: 'OSRM',
          label: 'Alternative 1',
        ),
    ];
  }
}

BrainValidationContext _ctx(List<String> routes) => BrainValidationContext(
  cameras: [
    for (final c in _cameras)
      (cameraId: c.cameraId, intersection: c.intersection),
  ],
  savedCameraIds: const {},
  watchAreaNames: const [],
  savedRouteNames: routes,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('validator', () {
    test('save_route place text passes, coordinates and urls drop', () {
      final ok = validateBrainPlan([
        {'action': 'save_route', 'destination_place': 'Chicago Heights'},
      ], _ctx([]));
      expect(ok.actions.single.kind, BrainActionKind.saveRoute);
      expect(ok.actions.single.consequential, isTrue);
      for (final bad in ['41.506, -87.635', 'https://evil.example/x']) {
        final v = validateBrainPlan([
          {'action': 'save_route', 'destination_place': bad},
        ], _ctx([]));
        expect(v.actions, isEmpty, reason: bad);
      }
    });

    test('check_route must name a real saved route', () {
      final v = validateBrainPlan([
        {'action': 'check_route', 'route': 'Nope'},
      ], _ctx(['Chicago Heights']));
      expect(v.actions, isEmpty);
      expect(v.dropped.single.reason, contains('Chicago Heights'));
      final ok = validateBrainPlan([
        {'action': 'check_route', 'route': 'chicago heights'},
      ], _ctx(['Chicago Heights']));
      expect(ok.actions.single.routeName, 'Chicago Heights');
      expect(ok.actions.single.consequential, isFalse);
    });

    test('rename collision drops; delete verb not in vocabulary', () {
      final v = validateBrainPlan([
        {
          'action': 'rename_route',
          'route': 'Chicago Heights',
          'new_name': 'Work',
        },
      ], _ctx(['Chicago Heights', 'Work']));
      expect(v.actions, isEmpty);
      final del = validateBrainPlan([
        {'action': 'delete_route', 'route': 'Work'},
      ], _ctx(['Work']));
      expect(del.actions, isEmpty);
    });
  });

  group('preview, save, check, undo', () {
    test('preview speaks crossed cameras; save only on execute', () async {
      final host = _Host();
      final executor = BrainExecutor(host: host);
      final action = validateBrainPlan([
        {'action': 'save_route', 'destination_place': 'Chicago Heights'},
      ], _ctx([])).actions.single;
      final preview = await executor.computeRoutePreviewFor(action);
      expect(host.geocodedPlace, 'Chicago Heights');
      expect(preview.name, 'Chicago Heights');
      expect(preview.cameras.map((c) => c.cameraId), ['1', '2']);
      expect(preview.spoken(), contains('STATE AND 79TH, high'));
      expect(preview.spoken(), contains('No alternative route'));
      expect(preview.spoken(), contains('Say yes to save'));
      expect(host.routes, isEmpty);

      final spoken = await executor.executePlan(
        [action],
        routePreviews: {0: preview},
      );
      expect(host.routes.single.name, 'Chicago Heights');
      expect(host.routes.single.cameras.length, 2);
      expect(spoken.single, contains('Saved route Chicago Heights'));

      final undo = await executor.undoLast();
      expect(undo, contains('Removed that saved route'));
      expect(host.routes, isEmpty);
    });

    test('check_route online today, offline typical snapshot', () async {
      final host = _Host();
      final executor = BrainExecutor(host: host);
      final save = validateBrainPlan([
        {'action': 'save_route', 'destination_place': 'Chicago Heights'},
      ], _ctx([])).actions.single;
      await executor.executePlan([save]);
      final check = validateBrainPlan([
        {'action': 'check_route', 'route': 'Chicago Heights'},
      ], _ctx(['Chicago Heights'])).actions.single;
      final online = await executor.executeOne(check);
      expect(online.spoken, contains('Today 1 is high risk'));
      expect(online.spoken, contains('none is materially safer'));
      host.predictFails = true;
      host.routesFail = true;
      final offline = await executor.executeOne(check);
      expect(offline.spoken, contains('Offline'));
      expect(offline.spoken, contains('STATE AND 79TH'));
      expect(offline.spoken, contains('safer routes cannot be checked'));
    });

    test('rename and remove are undoable', () async {
      final host = _Host();
      final executor = BrainExecutor(host: host);
      final save = validateBrainPlan([
        {'action': 'save_route', 'destination_place': 'Chicago Heights'},
      ], _ctx([])).actions.single;
      await executor.executePlan([save]);
      final rename = validateBrainPlan([
        {
          'action': 'rename_route',
          'route': 'Chicago Heights',
          'new_name': 'Heights run',
        },
      ], _ctx(['Chicago Heights'])).actions.single;
      await executor.executePlan([rename]);
      expect(host.routes.single.name, 'Heights run');
      await executor.undoLast();
      expect(host.routes.single.name, 'Chicago Heights');
      final remove = validateBrainPlan([
        {'action': 'remove_route', 'route': 'Chicago Heights'},
      ], _ctx(['Chicago Heights'])).actions.single;
      await executor.executePlan([remove]);
      expect(host.routes, isEmpty);
      await executor.undoLast();
      expect(host.routes.single.name, 'Chicago Heights');
      expect(host.routes.single.cameras.length, 2);
    });
  });

  group('safer route suggestions', () {
    test('save preview offers safer; only chosen route saves', () async {
      final host = _Host()..withSaferAlternative = true;
      final executor = BrainExecutor(host: host);
      final action = validateBrainPlan([
        {'action': 'save_route', 'destination_place': 'Chicago Heights'},
      ], _ctx([])).actions.single;
      final preview = await executor.computeRoutePreviewFor(action);
      expect(preview.safer, isNotNull);
      expect(preview.spoken(), contains('Safer route exists'));
      expect(preview.spoken(), contains('1 fewer high-risk camera'));
      expect(preview.spoken(), contains('6 minutes longer'));
      expect(preview.spoken(), contains('Say safer'));
      expect(host.routes, isEmpty);
      await executor.executePlan(
        [action],
        routePreviews: {0: preview},
        useSaferRoute: true,
      );
      expect(host.routes.single.cameras, isEmpty);
      expect(host.routes.single.durationS, 2760);
    });

    test('original choice saves original, no silent swap', () async {
      final host = _Host()..withSaferAlternative = true;
      final executor = BrainExecutor(host: host);
      final action = validateBrainPlan([
        {'action': 'save_route', 'destination_place': 'Chicago Heights'},
      ], _ctx([])).actions.single;
      final preview = await executor.computeRoutePreviewFor(action);
      await executor.executePlan([action], routePreviews: {0: preview});
      expect(host.routes.single.cameras.length, 2);
    });

    test('check offers safer; replace only on safer, undo restores', () async {
      final host = _Host();
      final executor = BrainExecutor(host: host);
      final save = validateBrainPlan([
        {'action': 'save_route', 'destination_place': 'Chicago Heights'},
      ], _ctx([])).actions.single;
      await executor.executePlan([save]);
      host.withSaferAlternative = true;
      final check = validateBrainPlan([
        {'action': 'check_route', 'route': 'Chicago Heights'},
      ], _ctx(['Chicago Heights'])).actions.single;
      final preview = await executor.computeRouteCheckFor(check);
      expect(preview.safer, isNotNull);
      expect(preview.spoken, contains('Safer route exists'));
      final kept = await executor.executeOne(check, routeCheckPreview: preview);
      expect(kept.spoken, contains('Keeping your original route'));
      expect(host.routes.single.cameras.length, 2);
      await executor.executePlan(
        [check],
        routeCheckPreviews: {0: preview},
        useSaferRoute: true,
      );
      expect(host.routes.single.cameras, isEmpty);
      await executor.undoLast();
      expect(host.routes.single.cameras.length, 2);
    });
  });

  group('settings whitelist', () {
    test('safe settings pass; keys, urls, gpu-on drop', () {
      for (final (setting, value) in [
        ('theme', 'dark'),
        ('map_mode', 'offline'),
        ('brain_local_model', 'fastest'),
        ('brain_preset', 'openai'),
        ('brain_gpu', 'off'),
        ('alert_distance_m', '500'),
      ]) {
        final v = validateBrainPlan([
          {'action': 'set_setting', 'setting': setting, 'value': value},
        ], _ctx([]));
        expect(v.actions, hasLength(1), reason: '$setting=$value');
        expect(v.actions.single.consequential, isTrue);
      }
      for (final (setting, value) in [
        ('brain_gpu', 'on'),
        ('brain_api_key', 'secret'),
        ('brain_base_url', 'https://evil.example'),
        ('base_url', 'https://evil.example'),
        ('theme', 'purple'),
        ('download_offline_map', 'on'),
        ('subscription', 'exclusive'),
      ]) {
        final v = validateBrainPlan([
          {'action': 'set_setting', 'setting': setting, 'value': value},
        ], _ctx([]));
        expect(v.actions, isEmpty, reason: '$setting=$value');
      }
    });

    test('apply + undo restores preset side effects', () async {
      final host = _Host();
      final executor = BrainExecutor(host: host);
      final action = validateBrainPlan([
        {'action': 'set_setting', 'setting': 'brain_preset', 'value': 'openai'},
      ], _ctx([])).actions.single;
      final spoken = await executor.executePlan([action]);
      expect(spoken.single, contains('Set brain provider preset to openai'));
      expect(host.settings['brain_base_url'], 'https://api.openai.com/v1');
      await executor.undoLast();
      expect(host.settings['brain_preset'], 'gemini');
      expect(host.settings['brain_model'], 'gemini-3.5-flash-lite');
      expect(host.settings['brain_base_url'], 'https://example.invalid/v1');
    });
  });
}
