// Brain direct commands for conditions / traffic / weather /
// school zone / camera status / camera report / route watch:
// deterministic parsing, validator gates, executor answers with
// graceful degradation, watch set/stop + undo, and voice routing
// (explicit brain forms, canonical phrases untouched).
import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/api/geocoding.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/api/routing.dart';
import 'package:redunator/services/area_watch_service.dart';
import 'package:redunator/services/brain_action.dart';
import 'package:redunator/services/brain_direct.dart';
import 'package:redunator/services/brain_executor.dart';
import 'package:redunator/services/brain_planner.dart';
import 'package:redunator/services/route_watch_service.dart';
import 'package:redunator/services/saved_route_service.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:redunator/services/voice_command_parser.dart';
import 'package:shared_preferences/shared_preferences.dart';

Intersection _cam(String id, String name, {String band = 'MEDIUM'}) =>
    Intersection(
      cameraId: id,
      intersection: name,
      latitude: 41.751,
      longitude: -87.624,
      typicalWeekdayPred: 7,
      typicalWeekendPred: 0,
      typicalWeekdayBand: band,
      typicalWeekendBand: band,
      typicalWeekdayScore: 0.2,
      typicalWeekendScore: 0.2,
      actualTestMean: null,
      camMeanPreTest: null,
    );

final _cameras = [
  _cam('1', 'STATE AND 79TH', band: 'HIGH'),
  _cam('2', 'HALSTED AND 95TH'),
];

SavedRoute _workRoute() => const SavedRoute(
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
      band: 'HIGH',
      score: 0.8,
    ),
  ],
  createdAtIso: '2026-12-27T12:00:00Z',
);

class _Host implements BrainHost, ConditionsHost, RouteWatchHost {
  final List<SavedRoute> routes = [_workRoute()];
  final Map<String, RouteWatch> watches = {};
  LiveConditions conditions = LiveConditions.fromJson({
    'weather': {'summary': 'clear and cold'},
    'traffic': {'level': 'light'},
    'school_zone': {'active': true},
    'cameras': [
      {
        'camera_id': '1',
        'intersection': 'STATE AND 79TH',
        'status': 'flashing',
      },
    ],
  });
  final List<Map<String, Object?>> reports = [];

  @override
  Future<List<Intersection>> cameras() async => _cameras;
  @override
  Future<Prediction> predict(String cameraId) async => Prediction(
    cameraId: cameraId,
    intersection: 'STATE AND 79TH',
    latitude: null,
    longitude: null,
    date: '2026-12-28',
    timestamp: null,
    dailyPrediction: 21,
    dailySource: 'model',
    riskScore: 0.6,
    riskLevel: 'HIGH',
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
  @override
  Future<({double latitude, double longitude})?> position() async => null;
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
  Future<void> renameSavedRoute(String id, String name) async {}
  @override
  Future<void> restoreSavedRoute(SavedRoute route) async => routes.add(route);
  @override
  Future<GeocodeResult> geocodePlace(String place) async => const GeocodeResult(
    label: 'Cicero and 55th, Chicago',
    lat: 41.795,
    lng: -87.745,
    type: 'intersection',
  );
  @override
  Future<RouteResult> routeBetween(LatLngPoint from, LatLngPoint to) async =>
      (await routesBetween(from, to)).first;
  @override
  Future<List<RouteResult>> routesBetween(
    LatLngPoint from,
    LatLngPoint to,
  ) async => [
    RouteResult(
      points: [LatLngPoint(41.751, -87.624), LatLngPoint(41.506, -87.635)],
      distanceM: 30000,
      durationS: 2400,
      source: 'OSRM',
    ),
  ];
  @override
  Map<String, String> settingsSnapshot() => const {};
  @override
  Future<String?> applySetting(String setting, String value) async => null;

  @override
  Future<LiveConditions> liveConditions({
    List<String> cameraIds = const [],
  }) async => conditions;

  @override
  Future<CameraReportResult> reportCamera({
    required CameraStatusKind reportType,
    String? cameraId,
    String? intersection,
    double? cameraLatitude,
    double? cameraLongitude,
  }) async {
    reports.add({
      'type': reportType.wire,
      'cameraId': cameraId,
      'intersection': intersection,
      'lat': cameraLatitude,
      'lon': cameraLongitude,
    });
    return CameraReportResult(reportType: reportType, id: 5);
  }

  @override
  RouteWatch? routeWatchFor(String routeId) => watches[routeId];
  @override
  Future<void> setRouteWatch(RouteWatch watch) async =>
      watches[watch.routeId] = watch;
  @override
  Future<void> removeRouteWatch(String routeId) async =>
      watches.remove(routeId);
}

BrainValidationContext _ctx() => BrainValidationContext(
  cameras: [
    for (final c in _cameras)
      (cameraId: c.cameraId, intersection: c.intersection),
  ],
  savedCameraIds: const {},
  watchAreaNames: const [],
  savedRouteNames: const ['Work'],
);

Future<List<String>> _runDirect(_Host host, String request) async {
  final direct = parseDirectBrainCommand(
    request,
    savedRouteNames: const ['Work'],
  );
  expect(direct, isNotNull, reason: request);
  final validation = validateBrainPlan(direct!, _ctx());
  expect(
    validation.dropped,
    isEmpty,
    reason: '$request -> ${validation.dropped.map((d) => d.spoken)}',
  );
  final executor = BrainExecutor(host: host);
  return executor.executePlan(validation.actions);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('direct parser', () {
    test('conditions forms', () {
      expect(parseDirectBrainCommand('conditions'), [
        {'action': 'check_conditions', 'focus': 'conditions'},
      ]);
      expect(parseDirectBrainCommand('how is the weather'), [
        {'action': 'check_conditions', 'focus': 'weather'},
      ]);
      expect(
        parseDirectBrainCommand(
          'traffic on my work route',
          savedRouteNames: ['Work'],
        ),
        [
          {'action': 'check_conditions', 'focus': 'traffic', 'route': 'Work'},
        ],
      );
      expect(parseDirectBrainCommand('are school zones active'), [
        {'action': 'check_conditions', 'focus': 'school_zone'},
      ]);
      expect(
        parseDirectBrainCommand(
          'any school zones on my route',
          savedRouteNames: ['Work'],
        ),
        [
          {
            'action': 'check_conditions',
            'focus': 'school_zone',
            'route': 'Work',
          },
        ],
      );
    });

    test('camera status forms', () {
      expect(parseDirectBrainCommand('camera status at state and 79th'), [
        {'action': 'camera_status', 'camera': 'State And 79th'},
      ]);
      expect(
        parseDirectBrainCommand('is the camera at state and 79th working'),
        [
          {'action': 'camera_status', 'camera': 'State And 79th'},
        ],
      );
      expect(
        parseDirectBrainCommand(
          'camera status on my work route',
          savedRouteNames: ['Work'],
        ),
        [
          {'action': 'camera_status', 'route': 'Work'},
        ],
      );
    });

    test('camera report forms', () {
      expect(
        parseDirectBrainCommand(
          'report the camera at state and 79th is flashing',
        ),
        [
          {
            'action': 'report_camera',
            'report_type': 'flashing',
            'camera': 'State And 79th',
          },
        ],
      );
      expect(parseDirectBrainCommand('state and 79th is out'), [
        {
          'action': 'report_camera',
          'report_type': 'out',
          'camera': 'State And 79th',
        },
      ]);
      expect(
        parseDirectBrainCommand('report a new camera at cicero and 55th'),
        [
          {
            'action': 'report_camera',
            'report_type': 'new',
            'place': 'Cicero And 55th',
          },
        ],
      );
      expect(
        parseDirectBrainCommand(
          'report the camera at halsted and 95th is gone',
        ),
        [
          {
            'action': 'report_camera',
            'report_type': 'removed',
            'camera': 'Halsted And 95th',
          },
        ],
      );
      // Ticket reporting is not a camera report.
      expect(parseDirectBrainCommand('report a ticket'), isNull);
    });

    test('watch route with schedule, defaults, and stop', () {
      expect(
        parseDirectBrainCommand(
          'watch my work route at 7 on weekdays',
          savedRouteNames: ['Work'],
        ),
        [
          {
            'action': 'watch_route',
            'route': 'Work',
            'hour': 7,
            'minute': 0,
            'weekdays': [1, 2, 3, 4, 5],
          },
        ],
      );
      expect(
        parseDirectBrainCommand(
          'watch my route, i leave at 6 30 in the morning on mondays and wednesdays, warn me 45 minutes before',
          savedRouteNames: ['Work'],
        ),
        [
          {
            'action': 'watch_route',
            'route': 'Work',
            'hour': 6,
            'minute': 30,
            'weekdays': [1, 3],
            'lead_minutes': 45,
          },
        ],
      );
      expect(
        parseDirectBrainCommand(
          'watch my route at seven thirty in the evening',
          savedRouteNames: ['Work'],
        ),
        [
          {'action': 'watch_route', 'route': 'Work', 'hour': 19, 'minute': 30},
        ],
      );
      expect(
        parseDirectBrainCommand('watch my route', savedRouteNames: ['Work']),
        [
          {'action': 'watch_route', 'route': 'Work'},
        ],
      );
      expect(
        parseDirectBrainCommand(
          'stop watching my work route',
          savedRouteNames: ['Work'],
        ),
        [
          {'action': 'stop_route_watch', 'route': 'Work'},
        ],
      );
      // Several saved + bare "my route" never guesses.
      expect(
        parseDirectBrainCommand(
          'watch my route',
          savedRouteNames: ['Work', 'Mom'],
        ),
        isNull,
      );
      // Bare watch with several saved IS a route-choice ask
      // (Gabriel, apk92) — schedule preserved in the pending
      // action; conditions asks still are not.
      final watchChoice = parseDirectRouteChoice(
        'watch my route at 7 weekdays',
        savedRouteNames: ['Work', 'Mom'],
      );
      expect(watchChoice!.options, ['Work', 'Mom']);
      expect(watchChoice.pendingAction!['action'], 'watch_route');
      expect(watchChoice.pendingAction!['hour'], 7);
      expect(
        parseDirectRouteChoice(
          'traffic on my route',
          savedRouteNames: ['Work', 'Mom'],
        ),
        isNull,
      );
    });
  });

  group('validator', () {
    test('new vocabulary validates; bad fields drop plainly', () {
      final ok = validateBrainPlan([
        {
          'action': 'watch_route',
          'route': 'Work',
          'hour': 7,
          'weekdays': ['mon', 'tue'],
        },
        {'action': 'check_conditions', 'focus': 'school zone'},
        {
          'action': 'report_camera',
          'report_type': 'out_of_service',
          'camera': 'STATE AND 79TH',
        },
      ], _ctx());
      expect(ok.dropped, isEmpty);
      expect(ok.actions[0].weekdays, [1, 2]);
      expect(ok.actions[1].conditionsFocus, 'school_zone');
      expect(ok.actions[2].reportType, 'out');
      expect(ok.needsConfirmation, isTrue);

      final bad = validateBrainPlan([
        {'action': 'watch_route', 'route': 'Work', 'lead_minutes': 20},
        {'action': 'report_camera', 'report_type': 'flashing'},
        {'action': 'report_camera', 'report_type': 'new'},
        {'action': 'check_conditions', 'focus': 'vibes'},
        {
          'action': 'check_conditions',
          'route': 'Work',
          'camera': 'STATE AND 79TH',
        },
      ], _ctx());
      expect(bad.actions, isEmpty);
      expect(bad.dropped, hasLength(5));
    });
  });

  group('executor', () {
    test('conditions, traffic, school zone, camera status answers', () async {
      final host = _Host();
      expect(
        (await _runDirect(host, 'conditions')).single,
        contains('clear and cold'),
      );
      expect(
        (await _runDirect(host, 'traffic on my work route')).single,
        contains('On your Work route'),
      );
      expect(
        (await _runDirect(host, 'are school zones active')).single,
        contains('school zones are active'),
      );
      expect(
        (await _runDirect(host, 'camera status at state and 79th')).single,
        contains('reported flashing'),
      );
      expect(
        (await _runDirect(host, 'camera status at halsted and 95th')).single,
        contains('reported active'),
      );
    });

    test('unavailable conditions degrade honestly', () async {
      final host = _Host()..conditions = LiveConditions.unavailable();
      expect(
        (await _runDirect(host, 'weather')).single,
        contains('not available from the backend yet'),
      );
      expect(
        (await _runDirect(host, 'camera status at state and 79th')).single,
        contains('assume cameras are active'),
      );
    });

    test('check route merges camera status + school zone', () async {
      final host = _Host();
      final spoken = await _runDirect(host, 'how is my work route');
      expect(spoken.single, contains('high risk'));
      expect(spoken.single, contains('STATE AND 79TH is reported flashing'));
      expect(spoken.single, contains('school zones are active'));
    });

    test('report camera sends public intersection only', () async {
      final host = _Host();
      final spoken = await _runDirect(
        host,
        'report the camera at state and 79th is flashing',
      );
      expect(spoken.single, contains('not your location'));
      expect(host.reports.single['type'], 'flashing');
      expect(host.reports.single['cameraId'], '1');

      final newSpoken = await _runDirect(
        host,
        'report a new camera at cicero and 55th',
      );
      expect(newSpoken.single, contains('a new camera'));
      expect(host.reports.last['type'], 'new');
      expect(host.reports.last['intersection'], 'Cicero And 55th');
      // Geocoded public point, not driver GPS (host position null).
      expect(host.reports.last['lat'], 41.795);
    });

    test('watch route set/stop with undo', () async {
      final host = _Host();
      final executor = BrainExecutor(host: host);
      final direct = parseDirectBrainCommand(
        'watch my work route at 7 on weekdays',
        savedRouteNames: ['Work'],
      )!;
      final validation = validateBrainPlan(direct, _ctx());
      expect(
        validation.actions.single.describe(),
        contains('watch your Work route'),
      );
      final spoken = await executor.executePlan(validation.actions);
      expect(spoken.single, contains('Watching your Work route'));
      expect(spoken.single, contains('recheck 30 minutes before'));
      expect(host.watches['route_work']!.departureHour, 7);

      expect(await executor.undoLast(), contains('no longer watched'));
      expect(host.watches, isEmpty);

      // Stop when not watching says so plainly.
      final stop = validateBrainPlan(
        parseDirectBrainCommand(
          'stop watching my work route',
          savedRouteNames: ['Work'],
        )!,
        _ctx(),
      );
      final stopSpoken = await executor.executePlan(stop.actions);
      expect(stopSpoken.single, contains('not being watched'));
    });
  });

  group('voice routing', () {
    test('new forms reach the brain; canonical phrases stay put', () {
      for (final phrase in [
        'conditions',
        'traffic on my route',
        'are school zones active',
        'camera status at state and 79th',
        'report the camera at state and 79th is flashing',
        'report a new camera at cicero and 55th',
        'watch my route at 7 on weekdays',
        'stop watching my work route',
      ]) {
        expect(
          parseVoiceCommand(phrase).kind,
          VoiceCommandKind.brainRequest,
          reason: phrase,
        );
      }
      expect(
        parseVoiceCommand('nearest camera').kind,
        VoiceCommandKind.nearestCamera,
      );
      expect(
        parseVoiceCommand('report a ticket').kind,
        VoiceCommandKind.reportTicket,
      );
      expect(
        parseVoiceCommand('risk at state and 79th').kind,
        VoiceCommandKind.riskAt,
      );
      expect(
        parseVoiceCommand('camera at state and 79th').kind,
        VoiceCommandKind.riskAt,
      );
      expect(
        parseVoiceCommand('safest time to leave').kind,
        VoiceCommandKind.safestLeave,
      );
    });
  });
}
