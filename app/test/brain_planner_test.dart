// AI brain Phase 2 (2026-12-15): departure / route-approach
// planning, mock-proven with fixture data. Mock brain (fake
// transport) + fixture hourly risk / closure / event / weather
// factors through a fake host. No real key, no network.
//
// Covered, per Gabriel's approval:
//  (a) valid plan -> spoken plan in one breath -> confirm sets
//      the departure alert; refusal sets nothing; undo cancels
//  (b) invalid destination / past arrive-by -> dropped with
//      closest real camera, one repair re-ask
//  (c) multi-stop cap, invalid stop, duplicate stop
//  (d) deterministic planning core: earlier-vs-latest choice,
//      closure/weather buffer, event factor, no-arrive-by,
//      leave-now-when-late
//  (e) planning phrases wake the brain; canonical deterministic
//      Freda commands are NOT captured
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/api/geocoding.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/api/routing.dart';
import 'package:redunator/services/area_watch_service.dart';
import 'package:redunator/services/brain_action.dart';
import 'package:redunator/services/brain_client.dart';
import 'package:redunator/services/brain_executor.dart';
import 'package:redunator/services/brain_planner.dart';
import 'package:redunator/services/brain_service.dart';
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

final _cameras = [
  _cam('1', 'STATE AND 79TH', 41.751, -87.624),
  _cam('4', 'STATE AND 63RD', 41.779, -87.624),
  _cam('2', 'CICERO AND I55', 41.809, -87.745),
  _cam('3', 'COLUMBUS AND ILLINOIS', 41.891, -87.620),
  _cam('5', 'ASHLAND AND 63RD', 41.779, -87.664),
  _cam('6', 'WESTERN AND 79TH', 41.751, -87.684),
  _cam('7', 'MADISON AND WESTERN', 41.881, -87.684),
];

/// Fixture hourly curves (predicted violations/hour, estimates).
/// Columbus peaks hard at 9; State 79th peaks at 8.
List<double> _curve(Map<int, double> byHour, {double base = 0.4}) => [
  for (var h = 0; h < 24; h++) byHour[h] ?? base,
];

final _hourly = <String, List<double>>{
  '1': _curve({6: 0.5, 7: 0.8, 8: 1.4, 9: 1.1, 10: 0.6}),
  '2': _curve({6: 0.3, 7: 0.5, 8: 0.9, 9: 0.7, 10: 0.4}),
  '3': _curve({6: 0.2, 7: 0.3, 8: 0.9, 9: 1.8, 10: 0.7}),
  '4': _curve({7: 0.4, 8: 0.6, 9: 0.5}),
  '5': _curve({7: 0.4, 8: 0.6, 9: 0.5}),
  '6': _curve({7: 0.4, 8: 0.6, 9: 0.5}),
  '7': _curve({7: 0.4, 8: 0.6, 9: 0.5}),
};

final _now = DateTime(2026, 12, 15, 6, 4); // Tuesday

BrainValidationContext _context() => BrainValidationContext(
  cameras: _cameras
      .map((c) => (cameraId: c.cameraId, intersection: c.intersection))
      .toList(),
  savedCameraIds: const {'1'},
  watchAreaNames: const ['COLUMBUS AND ILLINOIS', 'SOUTH SIDE HOME'],
  now: _now,
);

PlanCamera _planCam(
  String id, {
  DepartureFactors factors = const DepartureFactors(),
}) {
  final camera = _cameras.firstWhere((c) => c.cameraId == id);
  return PlanCamera(
    cameraId: id,
    name: camera.intersection,
    hourly: _hourly[id]!,
    factors: factors,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('deterministic planning core', () {
    test('earlier departure recommended when it clearly cuts risk', () {
      // Arrive Columbus by 9, 40-min stated drive, 1 closure
      // (+5 buffer): latest leave 8:15 passes at 9 (1.8);
      // leaving 7:15 passes at 8 (0.9) — a 50% cut.
      final plan = computeDeparturePlan(
        now: _now,
        destinationName: 'COLUMBUS AND ILLINOIS',
        stopNames: const [],
        camerasInOrder: [
          _planCam(
            '3',
            factors: const DepartureFactors(
              closures: [
                (label: 'full closure on 239 S CANAL ST', distanceM: 300),
              ],
            ),
          ),
        ],
        arriveBy: DateTime(2026, 12, 15, 9),
        driveMinutes: 40,
        driveSource: DriveTimeSource.driverStated,
      );
      expect(plan.departAt, DateTime(2026, 12, 15, 7, 15));
      expect(plan.estimatedArrival, DateTime(2026, 12, 15, 8));
      expect(plan.bufferMinutes, 5);
      expect(plan.riskTotal, closeTo(0.9, 1e-9));
      expect(plan.latestDepartAt, DateTime(2026, 12, 15, 8, 15));
      expect(plan.latestRiskTotal, closeTo(1.8, 1e-9));
      expect(plan.alternativeDepartAt, plan.latestDepartAt);
      final spoken = plan.spoken(_now);
      // ignore: avoid_print
      print('SAMPLE PLAN 1: $spoken');
      expect(spoken, contains('leave at 7:15 in the morning'));
      expect(spoken, contains('full closure on 239 S CANAL ST'));
      expect(spoken, contains('Hourly numbers are estimates'));
      expect(spoken, contains('Maps does the navigation'));
    });

    test('latest departure kept when earlier gain is small', () {
      final plan = computeDeparturePlan(
        now: _now,
        destinationName: 'STATE AND 63RD',
        stopNames: const [],
        camerasInOrder: [_planCam('4')],
        arriveBy: DateTime(2026, 12, 15, 9),
        driveMinutes: 30,
        driveSource: DriveTimeSource.driverStated,
      );
      // Latest leave 8:30 passes 9 (0.5); 7:30 passes 8 (0.6)
      // is worse, so latest stands.
      expect(plan.departAt, DateTime(2026, 12, 15, 8, 30));
      expect(plan.alternativeDepartAt, isNull);
    });

    test('closure + wet weather buffer, event note, multi-stop', () {
      final plan = computeDeparturePlan(
        now: DateTime(2026, 12, 15, 6, 30),
        destinationName: 'STATE AND 79TH',
        stopNames: const ['CICERO AND I55'],
        camerasInOrder: [
          _planCam(
            '2',
            factors: const DepartureFactors(
              closures: [
                (label: 'partial closure on 300 S CANAL ST', distanceM: 500),
                (label: 'curblane closure on 400 S CANAL ST', distanceM: 700),
              ],
              precipitationMm: 2.4,
              riskMultiplier: 1.1,
            ),
          ),
          _planCam(
            '1',
            factors: const DepartureFactors(
              events: ['Bulls game at United Center'],
              riskMultiplier: 1.1,
            ),
          ),
        ],
        arriveBy: DateTime(2026, 12, 15, 10),
        driveMinutes: 50,
        driveSource: DriveTimeSource.distanceEstimate,
      );
      // 2 closures = 10 min (cap 15) + wet 5 = 15 buffer.
      expect(plan.bufferMinutes, 15);
      expect(plan.cameraCount, 2);
      final spoken = plan.spoken(DateTime(2026, 12, 15, 6, 30));
      // ignore: avoid_print
      print('SAMPLE PLAN 2: $spoken');
      expect(spoken, contains('via CICERO AND I55'));
      expect(spoken, contains('partial closure'));
      expect(spoken, contains('Bulls game at United Center'));
      expect(spoken, contains('rain is falling'));
      expect(spoken, contains('rough 50 minute drive estimate'));
    });

    test('no arrive-by: calmest departure in the next hours', () {
      final plan = computeDeparturePlan(
        now: DateTime(2026, 12, 15, 7, 30),
        destinationName: 'COLUMBUS AND ILLINOIS',
        stopNames: const [],
        camerasInOrder: [_planCam('3')],
        arriveBy: null,
        driveMinutes: 40,
        driveSource: DriveTimeSource.driverStated,
      );
      // Pass hours: leave 7:30->8 (0.9), 8:30->9 (1.8),
      // 9:30->10 (0.7), 10:30->11 (0.4 base). Calmest 10:30
      // within the 4-hour window (ties earliest at base).
      expect(plan.arriveBy, isNull);
      expect(plan.departAt, DateTime(2026, 12, 15, 10, 30));
      expect(plan.alternativeDepartAt, DateTime(2026, 12, 15, 7, 30));
      final spoken = plan.spoken(DateTime(2026, 12, 15, 7, 30));
      // ignore: avoid_print
      print('SAMPLE PLAN 3: $spoken');
      expect(spoken, contains('no arrival time given'));
      expect(spoken, contains('Leaving now instead'));
    });

    test('leave now and late, said plainly', () {
      final plan = computeDeparturePlan(
        now: DateTime(2026, 12, 15, 8, 40),
        destinationName: 'COLUMBUS AND ILLINOIS',
        stopNames: const [],
        camerasInOrder: [_planCam('3')],
        arriveBy: DateTime(2026, 12, 15, 9),
        driveMinutes: 40,
        driveSource: DriveTimeSource.driverStated,
      );
      expect(plan.leaveNow, isTrue);
      expect(plan.departAt, DateTime(2026, 12, 15, 8, 40));
      expect(plan.lateByMinutes, 20);
      expect(plan.spoken(DateTime(2026, 12, 15, 8, 40)), contains('leave now'));
      expect(
        plan.spoken(DateTime(2026, 12, 15, 8, 40)),
        contains('20 minutes late'),
      );
    });

    test('same inputs, same plan (deterministic)', () {
      DeparturePlan run() => computeDeparturePlan(
        now: _now,
        destinationName: 'COLUMBUS AND ILLINOIS',
        stopNames: const ['CICERO AND I55'],
        camerasInOrder: [_planCam('2'), _planCam('3')],
        arriveBy: DateTime(2026, 12, 15, 9),
        driveMinutes: 45,
        driveSource: DriveTimeSource.driverStated,
      );
      expect(run().spoken(_now), run().spoken(_now));
      expect(run().departAt, run().departAt);
    });
  });

  group('validator: departure actions', () {
    test('valid plan_departure: saved area, stops, drive time', () {
      final result = validateBrainPlan([
        {
          'action': 'plan_departure',
          'destination': 'SOUTH SIDE HOME',
          'arrive_by_hour': 9,
          'arrive_by_minute': 30,
          'stops': ['CICERO AND I55', 'STATE AND 63RD'],
          'drive_minutes': 40,
        },
      ], _context());
      expect(result.dropped, isEmpty);
      final action = result.actions.single;
      expect(action.destinationAreaName, 'SOUTH SIDE HOME');
      expect(action.destinationCameraId, isNull);
      expect(action.stops.map((s) => s.cameraId), ['2', '4']);
      expect(action.driveMinutes, 40);
      expect(action.consequential, isTrue);
      expect(action.describe(), contains('plan your drive to SOUTH SIDE HOME'));
    });

    test('destination camera beats fuzzy area; exact area wins', () {
      final byCamera = validateBrainPlan([
        {'action': 'plan_departure', 'destination': 'STATE AND 79TH'},
      ], _context());
      expect(byCamera.actions.single.destinationCameraId, '1');
      // Watch area named exactly like a camera: the saved
      // place wins on an exact match.
      final byArea = validateBrainPlan([
        {'action': 'plan_departure', 'destination': 'COLUMBUS AND ILLINOIS'},
      ], _context());
      expect(
        byArea.actions.single.destinationAreaName,
        'COLUMBUS AND ILLINOIS',
      );
    });

    test('unknown destination dropped with closest real camera', () {
      final result = validateBrainPlan([
        {'action': 'plan_departure', 'destination': 'MADISON AND WACKER'},
        {'action': 'plan_departure', 'destination': 'home'},
      ], _context());
      expect(result.actions, isEmpty);
      expect(result.dropped.length, 2);
      expect(result.dropped[0].reason, contains('MADISON'));
      expect(result.dropped[0].reason, contains('closest real camera'));
      expect(result.dropped[1].reason, contains('saved areas are'));
      expect(result.dropped[1].reason, contains('SOUTH SIDE HOME'));
    });

    test('past arrive-by today rejected; tomorrow and no-day pass', () {
      final past = validateBrainPlan([
        {
          'action': 'plan_departure',
          'destination': 'STATE AND 79TH',
          'arrive_by_hour': 5,
          'day': 'today',
        },
      ], _context());
      expect(past.actions, isEmpty);
      expect(past.dropped.single.reason, contains('already past'));

      final tomorrow = validateBrainPlan([
        {
          'action': 'plan_departure',
          'destination': 'STATE AND 79TH',
          'arrive_by_hour': 5,
          'day': 'tomorrow',
        },
      ], _context());
      expect(tomorrow.actions.length, 1);

      // No day + passed time = tomorrow, resolved and labelled
      // by the executor, not silently dropped.
      final noDay = validateBrainPlan([
        {
          'action': 'plan_departure',
          'destination': 'STATE AND 79TH',
          'arrive_by_hour': 5,
        },
      ], _context());
      expect(noDay.actions.length, 1);
    });

    test('multi-stop cap, invalid stop, duplicate, destination stop', () {
      final result = validateBrainPlan([
        {
          'action': 'plan_departure',
          'destination': 'STATE AND 79TH',
          'stops': [
            'CICERO AND I55',
            'STATE AND 63RD',
            'COLUMBUS AND ILLINOIS',
            'ASHLAND AND 63RD',
            'WESTERN AND 79TH',
          ],
        },
        {
          'action': 'plan_departure',
          'destination': 'STATE AND 79TH',
          'stops': ['MADISON AND WACKER'],
        },
        {
          'action': 'plan_departure',
          'destination': 'STATE AND 79TH',
          'stops': ['CICERO AND I55', 'Cicero and I55'],
        },
        {
          'action': 'plan_departure',
          'destination': 'STATE AND 79TH',
          'stops': ['STATE AND 79TH'],
        },
      ], _context());
      expect(result.actions, isEmpty);
      expect(result.dropped.length, 4);
      expect(
        result.dropped[0].reason,
        contains('at most $kBrainMaxPlanStops stops'),
      );
      expect(result.dropped[1].reason, contains('closest real camera'));
      expect(result.dropped[2].reason, contains('listed twice'));
      expect(result.dropped[3].reason, contains('also listed as a stop'));
    });

    test('invented departure time and bad drive_minutes dropped', () {
      final result = validateBrainPlan([
        {
          'action': 'plan_departure',
          'destination': 'STATE AND 79TH',
          'depart_at': '7:15',
        },
        {
          'action': 'set_departure_alert',
          'destination': 'STATE AND 79TH',
          'drive_minutes': 900,
        },
        {
          'action': 'set_departure_alert',
          'destination': 'STATE AND 79TH',
          'arrive_by_minute': 30,
        },
      ], _context());
      expect(result.actions, isEmpty);
      expect(result.dropped[0].reason, contains('invented field'));
      expect(result.dropped[1].reason, contains('drive_minutes'));
      expect(result.dropped[2].reason, contains('arrive_by_minute'));
    });
  });

  group('parser routing: planning vs deterministic', () {
    test('planning phrases wake the brain', () {
      for (final phrase in [
        'get me to State and 79th by 9',
        'take me to Columbus and Illinois by 9 30',
        'plan my drive to Cicero and I55',
        'plan my drive home with a stop at State and 63rd',
        'when do i need to leave to be at State and 79th by 9',
        'what time do i need to leave for Columbus and Illinois',
        'i need to leave by 8',
        'leave for work by 9',
        'set a departure alert for State and 79th',
        'can you drive me to State and 79th by 9',
        'get me home the safest way',
      ]) {
        expect(
          parseVoiceCommand(phrase).kind,
          VoiceCommandKind.brainRequest,
          reason: phrase,
        );
      }
    });

    test('canonical deterministic commands are not captured', () {
      final canonical = <String, VoiceCommandKind>{
        'nearest camera': VoiceCommandKind.nearestCamera,
        'risk at State and 79th': VoiceCommandKind.riskAt,
        'how bad is Cicero and I 55': VoiceCommandKind.riskAt,
        'what about Columbus and Illinois': VoiceCommandKind.riskAt,
        'State and 79th': VoiceCommandKind.riskAt,
        'safest time to leave': VoiceCommandKind.safestLeave,
        'when should i leave': VoiceCommandKind.safestLeave,
        'best time to leave': VoiceCommandKind.safestLeave,
        'read my digest': VoiceCommandKind.readDigest,
        'report a ticket': VoiceCommandKind.reportTicket,
        'help': VoiceCommandKind.help,
        'stop': VoiceCommandKind.stop,
        'repeat that': VoiceCommandKind.repeat,
        'undo that': VoiceCommandKind.undoThat,
        'play some music': VoiceCommandKind.unknown,
      };
      canonical.forEach((phrase, kind) {
        expect(parseVoiceCommand(phrase).kind, kind, reason: phrase);
      });
    });
  });

  group('mock brain departure planning end to end', () {
    late _FakeHost host;
    late _MockBrainTransport transport;
    late MemoryBrainKeyStore keyStore;
    late BrainService brain;
    late _FakeEngine engine;
    late _FakeTts tts;
    late VoiceCommandService voice;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      host = _FakeHost();
      transport = _MockBrainTransport();
      keyStore = MemoryBrainKeyStore();
      await keyStore.writeKey('sk-mock-key');
      brain = BrainService(
        host: host,
        configProvider: () => const BrainConfig(
          provider: BrainProvider.api,
          presetId: 'openai',
          baseUrl: 'https://api.openai.com/v1',
          model: 'mock-model',
        ),
        keyStore: keyStore,
        transport: transport,
        now: () => _now,
      );
      brain.enabled = true;
      engine = _FakeEngine();
      tts = _FakeTts();
      voice = VoiceCommandService(
        engine: engine,
        tts: tts,
        data: _FakeData(host),
        enabled: true,
        brain: brain,
      );
    });

    tearDown(() => voice.dispose());

    Future<void> ask(String request) => voice.execute(
      VoiceCommand(
        VoiceCommandKind.brainRequest,
        brainRequest: request,
        rawText: request,
      ),
    );

    test(
      '(a) valid plan: spoken plan, confirm sets alert, undo cancels',
      () async {
        host.factors['3'] = const DepartureFactors(
          closures: [(label: 'full closure on 239 S CANAL ST', distanceM: 300)],
          events: ['Bulls game at United Center'],
        );
        transport.respondWith({
          'actions': [
            {
              'action': 'plan_departure',
              'destination': 'COLUMBUS AND ILLINOIS',
              'arrive_by_hour': 9,
              'drive_minutes': 40,
            },
          ],
        });
        await ask(
          'get me to columbus and illinois by 9, its a 40 minute drive',
        );
        // The plan itself is the readback: real numbers, estimate
        // label, Maps boundary, then the confirmation ask.
        final readback = tts.spoken.last;
        expect(readback, contains('Plan for COLUMBUS AND ILLINOIS'));
        expect(readback, contains('leave at 7:15 in the morning'));
        expect(readback, contains('combined hourly estimate about 0.9'));
        expect(readback, contains('full closure on 239 S CANAL ST'));
        expect(readback, contains('Bulls game at United Center'));
        expect(readback, contains('Hourly numbers are estimates'));
        expect(readback, contains('Maps does the navigation'));
        expect(readback, contains('Say yes to set a departure alert'));
        expect(voice.phase, VoicePhase.confirming);
        // Nothing set before the yes.
        expect(host.departureAlerts, isEmpty);

        engine.emit(const VoiceFinal('yes'));
        await pumpEventQueue();
        expect(host.departureAlerts.length, 1);
        expect(host.departureAlerts.single.when, DateTime(2026, 12, 15, 7, 15));
        expect(
          host.departureAlerts.single.destinationName,
          'COLUMBUS AND ILLINOIS',
        );
        expect(tts.spoken.last, contains('Departure alert set'));
        final log = await brain.executor.log.entries();
        expect(log.single.actionWire, 'plan_departure');

        await voice.execute(
          const VoiceCommand(VoiceCommandKind.undoThat, rawText: 'undo that'),
        );
        expect(host.cancelledAlerts, [host.departureAlerts.single.id]);
        expect(tts.spoken.last, contains('alert is cancelled'));
      },
    );

    test('(a2) refusal: plan heard, nothing set', () async {
      transport.respondWith({
        'actions': [
          {
            'action': 'plan_departure',
            'destination': 'STATE AND 79TH',
            'arrive_by_hour': 9,
            'drive_minutes': 40,
          },
        ],
      });
      await ask('get me to state and 79th by 9');
      expect(tts.spoken.last, contains('Plan for STATE AND 79TH'));
      engine.emit(const VoiceFinal('no'));
      await pumpEventQueue();
      expect(tts.spoken.last, contains('cancelled'));
      expect(host.departureAlerts, isEmpty);
      expect(await brain.executor.log.entries(), isEmpty);
    });

    test('(b) invalid destination: repair once, then valid plan', () async {
      transport
        ..respondWith({
          'actions': [
            {
              'action': 'plan_departure',
              'destination': 'MADISON AND WACKER',
              'arrive_by_hour': 9,
            },
          ],
        })
        ..respondWith({
          'actions': [
            {
              'action': 'plan_departure',
              'destination': 'COLUMBUS AND ILLINOIS',
              'arrive_by_hour': 9,
              'drive_minutes': 40,
            },
          ],
        });
      await ask('get me downtown by 9');
      expect(transport.requests.length, 2);
      expect(transport.requests[1].body, contains('MADISON'));
      expect(transport.requests[1].body, contains('closest real camera'));
      expect(tts.spoken.last, contains('Plan for COLUMBUS AND ILLINOIS'));
      expect(tts.spoken.last, isNot(contains('dropped')));
    });

    test('(b2) still invalid after repair: dropped, no alert', () async {
      transport
        ..respondWith({
          'actions': [
            {'action': 'plan_departure', 'destination': 'the moon'},
          ],
        })
        ..respondWith({
          'actions': [
            {'action': 'plan_departure', 'destination': 'the moon'},
          ],
        });
      await ask('get me to the moon');
      expect(transport.requests.length, 2);
      expect(tts.spoken.last, contains('I dropped 1 step'));
      expect(tts.spoken.last, contains('saved areas are'));
      expect(host.departureAlerts, isEmpty);
    });

    test('(c) multi-stop plan spoken via stops, alert at departure', () async {
      transport.respondWith({
        'actions': [
          {
            'action': 'plan_departure',
            'destination': 'SOUTH SIDE HOME',
            'arrive_by_hour': 10,
            'stops': ['CICERO AND I55', 'STATE AND 63RD'],
            'drive_minutes': 50,
          },
        ],
      });
      await ask('plan my drive home by 10 via cicero and state 63rd');
      expect(tts.spoken.last, contains('Plan for SOUTH SIDE HOME'));
      expect(
        tts.spoken.last,
        contains('via CICERO AND I55, then STATE AND 63RD'),
      );
      engine.emit(const VoiceFinal('yes'));
      await pumpEventQueue();
      expect(host.departureAlerts.length, 1);
      expect(host.departureAlerts.single.destinationName, 'SOUTH SIDE HOME');
    });

    test('set_departure_alert direct, tomorrow labelled', () async {
      transport.respondWith({
        'actions': [
          {
            'action': 'set_departure_alert',
            'destination': 'STATE AND 79TH',
            'arrive_by_hour': 5,
            'day': 'tomorrow',
            'drive_minutes': 30,
          },
        ],
      });
      await ask('set a departure alert to be at state and 79th by 5 tomorrow');
      expect(tts.spoken.last, contains('tomorrow'));
      engine.emit(const VoiceFinal('yes'));
      await pumpEventQueue();
      expect(host.departureAlerts.single.when.day, 16);
    });

    test('privacy: planning request sends names/times only', () async {
      transport.respondWith({
        'actions': [
          {
            'action': 'plan_departure',
            'destination': 'STATE AND 79TH',
            'arrive_by_hour': 9,
          },
        ],
      });
      await ask('get me to state and 79th by 9');
      final body = transport.requests.single.body;
      expect(body, contains('STATE AND 79TH'));
      expect(body, isNot(contains('41.751')));
      expect(body, isNot(contains('-87.624')));
      expect(body.toLowerCase(), isNot(contains('latitude')));
      expect(body.toLowerCase(), isNot(contains('longitude')));
      expect(body, isNot(contains('sk-mock-key')));
      // The computed plan never goes back to the brain.
      expect(body, isNot(contains('combined hourly estimate')));
    });
  });
}

class _MockBrainTransport implements BrainTransport {
  final List<({Uri uri, Map<String, String> headers, String body})> requests =
      [];
  final List<String> _responses = [];

  void respondWith(Map<String, dynamic> plan) => _responses.add(
    jsonEncode({
      'choices': [
        {
          'message': {'content': jsonEncode(plan)},
        },
      ],
    }),
  );

  @override
  Future<({int statusCode, String body})> postJson(
    Uri uri, {
    required Map<String, String> headers,
    required String body,
    required Duration timeout,
  }) async {
    requests.add((uri: uri, headers: headers, body: body));
    if (_responses.isEmpty) {
      return (
        statusCode: 200,
        body: '{"choices":[{"message":{"content":"{\\"actions\\":[]}"}}]}',
      );
    }
    return (statusCode: 200, body: _responses.removeAt(0));
  }
}

class _FakeHost implements BrainHost {
  final List<SavedIntersection> savedList = [
    SavedIntersection(
      cameraId: '1',
      intersection: 'STATE AND 79TH',
      latitude: 41.751,
      longitude: -87.624,
    ),
  ];
  final List<WatchArea> areas = [
    WatchArea(
      id: 'a1',
      name: 'COLUMBUS AND ILLINOIS',
      latitude: 41.891,
      longitude: -87.620,
      radiusM: 1000,
    ),
    WatchArea(
      id: 'a2',
      name: 'SOUTH SIDE HOME',
      latitude: 41.751,
      longitude: -87.624,
      radiusM: 1000,
    ),
  ];
  final Map<String, DepartureFactors> factors = {};
  final List<({int id, String cameraName, DateTime when})> scheduledAlerts = [];
  final List<({int id, String destinationName, DateTime when})>
  departureAlerts = [];
  final List<int> cancelledAlerts = [];
  int digestHour = 7;
  int digestMinute = 0;
  int _nextAlertId = 4001;

  @override
  Future<List<Intersection>> cameras() async => _cameras;

  @override
  Future<Prediction> predict(String cameraId) async => Prediction(
    cameraId: cameraId,
    intersection: _cameras
        .firstWhere((c) => c.cameraId == cameraId)
        .intersection,
    latitude: 41.751,
    longitude: -87.624,
    date: '2026-12-15',
    timestamp: null,
    dailyPrediction: 26.7,
    dailySource: 'model',
    riskScore: 0.76,
    riskLevel: 'HIGH',
    confidence: 0.8,
    reasons: const ['fixture'],
    hourly: [
      for (var h = 0; h < 24; h++)
        HourlyEntry(
          hour: h,
          predictedViolations: _hourly[cameraId]![h],
          band: 'MEDIUM',
          riskScore: 0.03,
          estimate: true,
        ),
    ],
    hourlyEstimateNote: 'estimate',
    hourlyMethod: 'proxy',
    hourlySum: 10,
    reconciliationError: 0,
    modelVersion: 2,
    nearestDistanceM: null,
  );

  @override
  Future<({double latitude, double longitude})?> position() async =>
      (latitude: 41.751, longitude: -87.624);

  @override
  List<SavedIntersection> saved() => List.unmodifiable(savedList);

  @override
  Future<void> saveCamera(Intersection camera) async {}

  @override
  Future<void> removeSavedCamera(String cameraId) async {}

  @override
  ({int hour, int minute}) digestTime() =>
      (hour: digestHour, minute: digestMinute);

  @override
  Future<void> setDigestTime(int hour, int minute) async {
    digestHour = hour;
    digestMinute = minute;
  }

  @override
  List<WatchArea> watchAreas() => List.unmodifiable(areas);

  @override
  Future<WatchArea> addWatchArea({
    required String name,
    required double latitude,
    required double longitude,
    required double radiusM,
  }) async => areas.first;

  @override
  Future<void> removeWatchArea(String id) async {}

  @override
  Future<int> scheduleOneOffAlert({
    required String cameraName,
    required DateTime when,
  }) async {
    final id = _nextAlertId++;
    scheduledAlerts.add((id: id, cameraName: cameraName, when: when));
    return id;
  }

  @override
  Future<void> cancelOneOffAlert(int notificationId) async =>
      cancelledAlerts.add(notificationId);

  @override
  Future<DepartureFactors> departureFactors(Intersection camera) async =>
      factors[camera.cameraId] ?? const DepartureFactors();

  @override
  Future<int> scheduleDepartureAlert({
    required String destinationName,
    required DateTime when,
  }) async {
    final id = _nextAlertId++;
    departureAlerts.add((id: id, destinationName: destinationName, when: when));
    return id;
  }

  @override
  Future<String> digestText() async => 'Your digest.';

  @override
  void openTicketReport() {}

  @override
  List<SavedRoute> savedRoutes() => const [];
  @override
  Future<SavedRoute> addSavedRoute(SavedRoute route) async => route;
  @override
  Future<void> removeSavedRoute(String id) async {}
  @override
  Future<void> renameSavedRoute(String id, String name) async {}
  @override
  Future<void> restoreSavedRoute(SavedRoute route) async {}
  @override
  Future<GeocodeResult> geocodePlace(String place) =>
      throw StateError('no geocode in fake');
  @override
  Future<RouteResult> routeBetween(LatLngPoint from, LatLngPoint to) =>
      throw StateError('no routing in fake');
  @override
  Future<List<RouteResult>> routesBetween(LatLngPoint from, LatLngPoint to) =>
      throw StateError('no routing in fake');
  @override
  Map<String, String> settingsSnapshot() => const {};
  @override
  Future<String?> applySetting(String setting, String value) async => null;
}

class _FakeData implements VoiceDataSource {
  _FakeData(this.host);
  final _FakeHost host;

  @override
  Future<List<Intersection>> cameras() => host.cameras();

  @override
  Future<Prediction> predict(String cameraId) => host.predict(cameraId);

  @override
  Future<({double latitude, double longitude})?> position() => host.position();

  @override
  List<SavedIntersection> saved() => host.saved();

  @override
  Future<String> digestText() => host.digestText();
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
