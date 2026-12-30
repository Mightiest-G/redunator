// Gabriel's apk92 phrases, end to end (2026-12-30):
// "Watch my route at 7 weekdays" with several saved routes
// asks which route (voice/tap), keeps the schedule, and
// confirms before watching; "Report this camera flashing"
// resolves the nearest real camera on the phone, names it
// in the confirmation, sends no GPS, and fails plainly
// with no location or when the nearest camera is too far.
// Safety/undo: nothing executes on the pick or on silence;
// a set watch undoes; a sent report says it cannot unsend.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/services/area_watch_service.dart';
import 'package:redunator/services/brain_client.dart';
import 'package:redunator/services/brain_executor.dart';
import 'package:redunator/services/brain_service.dart';
import 'package:redunator/services/route_watch_service.dart';
import 'package:redunator/services/saved_route_service.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:redunator/services/spoken_alert_service.dart';
import 'package:redunator/services/voice_command_parser.dart';
import 'package:redunator/services/voice_command_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

Intersection _cam(String id, String name, double lat, double lng) =>
    Intersection(
      cameraId: id,
      intersection: name,
      latitude: lat,
      longitude: lng,
      typicalWeekdayPred: 26.7,
      typicalWeekendPred: 18.0,
      typicalWeekdayBand: 'HIGH',
      typicalWeekendBand: 'HIGH',
      typicalWeekdayScore: 0.76,
      typicalWeekendScore: 0.51,
      actualTestMean: null,
      camMeanPreTest: null,
    );

SavedRoute _route(String id, String name) => SavedRoute(
  id: id,
  name: name,
  destinationLabel: name,
  originLabel: 'Home',
  destinationLat: 41.5,
  destinationLng: -87.6,
  originLat: 41.75,
  originLng: -87.62,
  distanceM: 10000,
  durationS: 1200,
  source: 'OSRM',
  cameras: const [],
  createdAtIso: '2026-12-30T00:00:00',
);

class _Host implements BrainHost, ConditionsHost, RouteWatchHost {
  final routes = [
    _route('r1', 'Chicago Heights'),
    _route('r2', 'West Pullman'),
  ];
  final camerasList = [
    _cam('1', 'STATE AND 79TH', 41.751, -87.624),
    _cam('2', 'CICERO AND I55', 41.809, -87.745),
  ];

  /// Driver position: ~110 m from STATE AND 79TH.
  ({double latitude, double longitude})? pos = (
    latitude: 41.750,
    longitude: -87.624,
  );

  final watches = <String, RouteWatch>{};
  final reports =
      <
        ({
          CameraStatusKind type,
          String? cameraId,
          String? intersection,
          double? lat,
          double? lng,
        })
      >[];

  bool camerasFail = false;
  @override
  Future<List<Intersection>> cameras() async {
    if (camerasFail) throw StateError('offline');
    return camerasList;
  }

  @override
  Future<({double latitude, double longitude})?> position() async => pos;
  @override
  List<SavedIntersection> saved() => const [];
  @override
  List<SavedRoute> savedRoutes() => routes;
  @override
  List<WatchArea> watchAreas() => const [];
  @override
  ({int hour, int minute}) digestTime() => (hour: 7, minute: 0);

  @override
  Future<CameraReportResult> reportCamera({
    required CameraStatusKind reportType,
    String? cameraId,
    String? intersection,
    double? cameraLatitude,
    double? cameraLongitude,
  }) async {
    reports.add((
      type: reportType,
      cameraId: cameraId,
      intersection: intersection,
      lat: cameraLatitude,
      lng: cameraLongitude,
    ));
    return CameraReportResult(reportType: reportType, id: 1);
  }

  @override
  RouteWatch? routeWatchFor(String routeId) => watches[routeId];
  @override
  Future<void> setRouteWatch(RouteWatch watch) async =>
      watches[watch.routeId] = watch;
  @override
  Future<void> removeRouteWatch(String routeId) async =>
      watches.remove(routeId);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused host member: ${invocation.memberName}');
}

class _FakeEngine implements VoiceInputEngine {
  final _controller = StreamController<VoiceInputEvent>.broadcast();
  void emit(VoiceInputEvent e) => _controller.add(e);
  @override
  Stream<VoiceInputEvent> get events => _controller.stream;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool> requestPermission() async => true;
  @override
  Future<bool> startCommand() async => true;
  @override
  Future<void> stopCommand() async {}
  @override
  Future<bool> startWake() async => true;
  @override
  Future<void> stopWake() async {}
}

class _FakeTts implements TtsEngine {
  final List<String> spoken = [];
  @override
  Future<void> speak(String text) async => spoken.add(text);
  @override
  Future<void> stop() async {}
}

class _FakeData implements VoiceDataSource {
  @override
  Future<List<Intersection>> cameras() async => const [];
  @override
  Future<Prediction> predict(String cameraId) => throw StateError('unused');
  @override
  Future<({double latitude, double longitude})?> position() async => null;
  @override
  List<SavedIntersection> saved() => const [];
  @override
  Future<String> digestText() async => '';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  late _Host host;
  late BrainService brain;
  late _FakeEngine engine;
  late _FakeTts tts;
  final services = <VoiceCommandService>[];

  VoiceCommandService makeService({
    Duration confirmationTimeout = const Duration(seconds: 30),
  }) {
    host = _Host();
    // No brain provider configured: both phrases are direct
    // commands and must work without any model.
    brain = BrainService(
      host: host,
      configProvider: () => const BrainConfig(),
      keyStore: MemoryBrainKeyStore(),
    )..enabled = true;
    engine = _FakeEngine();
    tts = _FakeTts();
    final service = VoiceCommandService(
      engine: engine,
      tts: tts,
      data: _FakeData(),
      enabled: true,
      brain: brain,
      confirmationTimeout: confirmationTimeout,
    );
    services.add(service);
    return service;
  }

  tearDown(() {
    for (final s in services) {
      s.dispose();
    }
    services.clear();
  });

  test('both phrases are direct commands, no model needed', () {
    makeService();
    expect(brain.hasDirectCommand('Watch my route at 7 weekdays'), isTrue);
    expect(brain.hasDirectCommand('Report this camera flashing'), isTrue);
  });

  test('watch bare route: voice pick, confirm names schedule, undo', () async {
    final service = makeService();
    await service.execute(parseVoiceCommand('Watch my route at 7 weekdays'));
    final request = service.confirmationRequest!;
    expect(request.kind, VoiceConfirmationKind.routeChoice);
    expect(request.options, ['Chicago Heights', 'West Pullman']);
    expect(tts.spoken.last, contains('Which route should I watch'));
    expect(tts.spoken.last, contains('7 in the morning'));
    expect(tts.spoken.last, contains('weekdays'));
    expect(host.watches, isEmpty);

    engine.emit(const VoiceFinal('two'));
    await pumpEventQueue();
    // Pick alone sets nothing: confirmation first, naming
    // the picked route and the preserved schedule.
    expect(host.watches, isEmpty);
    final confirm = service.confirmationRequest!;
    expect(confirm.kind, VoiceConfirmationKind.brainPlan);
    expect(confirm.body, contains('West Pullman'));
    expect(confirm.body, contains('7 in the morning'));
    expect(confirm.body, contains('weekdays'));

    engine.emit(const VoiceFinal('yes'));
    await pumpEventQueue();
    final watch = host.watches['r2']!;
    expect(watch.departureHour, 7);
    expect(watch.departureMinute, 0);
    expect(watch.weekdays, {1, 2, 3, 4, 5});
    expect(tts.spoken.last, contains('Watching your West Pullman route'));

    final undo = await brain.undoLast();
    expect(undo, contains('Undone'));
    expect(host.watches, isEmpty);
  });

  test('watch bare route: tap pick + tap confirm; no = nothing', () async {
    final service = makeService();
    await service.execute(parseVoiceCommand('watch my root at seven weekly'));
    expect(service.confirmationRequest!.options, hasLength(2));
    await service.chooseRouteByTap('Chicago Heights');
    expect(host.watches, isEmpty);
    expect(service.confirmationRequest!.body, contains('Chicago Heights'));
    await service.confirmByTap(false);
    expect(host.watches, isEmpty);
    expect(tts.spoken.last, contains('cancelled'));
  });

  test('watch choice timeout cancels, nothing watched', () async {
    final service = makeService(
      confirmationTimeout: const Duration(milliseconds: 60),
    );
    await service.execute(parseVoiceCommand('Watch my route at 7 weekdays'));
    expect(service.confirmationRequest, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(service.confirmationRequest, isNull);
    expect(host.watches, isEmpty);
    expect(tts.spoken.last, contains('cancelled'));
    expect(tts.spoken.last, contains('Nothing is being watched'));
  });

  test('report this camera flashing: nearest named, no GPS sent', () async {
    final service = makeService();
    await service.execute(parseVoiceCommand('Report this camera flashing'));
    final confirm = service.confirmationRequest!;
    expect(confirm.kind, VoiceConfirmationKind.brainPlan);
    expect(confirm.body, contains('STATE AND 79TH'));
    expect(confirm.body, contains('flashing'));
    expect(host.reports, isEmpty); // nothing before yes

    await service.confirmByTap(true);
    final report = host.reports.single;
    expect(report.type, CameraStatusKind.flashing);
    expect(report.cameraId, '1');
    expect(report.intersection, 'STATE AND 79TH');
    // The public camera's coordinates, never the driver's.
    expect(report.lat, 41.751);
    expect(report.lat, isNot(host.pos!.latitude));
    expect(tts.spoken.last, contains('Reported STATE AND 79TH as flashing'));
    expect(tts.spoken.last, contains('not your location'));

    final undo = await brain.undoLast();
    expect(undo, contains('cannot be undone'));
  });

  test('report that camera out resolves kind + nearest', () async {
    makeService();
    final proposal = await brain.propose('report that camera is out');
    expect(proposal.needsConfirmation, isTrue);
    expect(proposal.actions.single.reportType, 'out');
    expect(proposal.actions.single.cameraName, 'STATE AND 79TH');
    expect(proposal.readback(), contains('STATE AND 79TH'));
    expect(proposal.readback(), contains('out of service'));
  });

  test('report this camera, no location: plain failure, no send', () async {
    final service = makeService();
    host.pos = null;
    await service.execute(parseVoiceCommand('Report this camera flashing'));
    expect(service.confirmationRequest, isNull);
    expect(host.reports, isEmpty);
    expect(tts.spoken.last, contains('I need your location'));
    expect(tts.spoken.last, contains('did not send a report'));
  });

  test('report this camera, camera list fails: plain failure', () async {
    final service = makeService();
    host.camerasFail = true;
    await service.execute(parseVoiceCommand('Report this camera flashing'));
    expect(service.confirmationRequest, isNull);
    expect(host.reports, isEmpty);
    expect(tts.spoken.last, contains('did not send a report'));
  });

  test('report this camera, nearest too far: plain failure', () async {
    final service = makeService();
    host.pos = (latitude: 41.60, longitude: -87.624); // ~16 km away
    await service.execute(parseVoiceCommand('Report this camera flashing'));
    expect(service.confirmationRequest, isNull);
    expect(host.reports, isEmpty);
    expect(tts.spoken.last, contains('STATE AND 79TH'));
    expect(tts.spoken.last, contains('too far'));
    expect(tts.spoken.last, contains('did not send a report'));
  });
}
