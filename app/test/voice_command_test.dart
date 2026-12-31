// Voice commands (Exclusive): parser shapes, fuzzy camera match,
// ambiguity confirmation, rejection guidance, wake state machine,
// barge-in/repeat — all headless with fakes. On-device recognition
// quality (car noise) is NOT proven here; see VOICE_COMMANDS.md.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:redunator/services/spoken_alert_service.dart';
import 'package:redunator/services/voice_command_parser.dart';
import 'package:redunator/services/voice_command_service.dart';

void main() {
  group('parser', () {
    test('command shapes', () {
      expect(
        parseVoiceCommand('nearest camera').kind,
        VoiceCommandKind.nearestCamera,
      );
      expect(
        parseVoiceCommand('closest camera to me').kind,
        VoiceCommandKind.nearestCamera,
      );
      expect(
        parseVoiceCommand('safest time to leave').kind,
        VoiceCommandKind.safestLeave,
      );
      expect(
        parseVoiceCommand('when should I leave').kind,
        VoiceCommandKind.safestLeave,
      );
      expect(
        parseVoiceCommand('read my digest').kind,
        VoiceCommandKind.readDigest,
      );
      expect(
        parseVoiceCommand('I got a ticket').kind,
        VoiceCommandKind.reportTicket,
      );
      expect(
        parseVoiceCommand('report a ticket').kind,
        VoiceCommandKind.reportTicket,
      );
      expect(parseVoiceCommand('stop').kind, VoiceCommandKind.stop);
      expect(parseVoiceCommand('quiet').kind, VoiceCommandKind.stop);
      expect(parseVoiceCommand('top').kind, VoiceCommandKind.stop);
      expect(parseVoiceCommand('repeat that').kind, VoiceCommandKind.repeat);
      expect(parseVoiceCommand('help').kind, VoiceCommandKind.help);
      expect(parseVoiceCommand('what can I say').kind, VoiceCommandKind.help);
    });

    test('risk at intersection, ordinal folding', () {
      final c = parseVoiceCommand('risk at State and seventy ninth');
      expect(c.kind, VoiceCommandKind.riskAt);
      expect(c.cameraQuery, 'state and 79th');
      final c2 = parseVoiceCommand('how bad is Cicero and I 55');
      expect(c2.kind, VoiceCommandKind.riskAt);
      expect(c2.cameraQuery, 'cicero and i 55');
      final c3 = parseVoiceCommand('Columbus and Illinois');
      expect(c3.kind, VoiceCommandKind.riskAt);
    });

    test('wake prefix stripped', () {
      expect(
        parseVoiceCommand('hey Freda nearest camera').kind,
        VoiceCommandKind.nearestCamera,
      );
      expect(stripWakePhrase('hey freda'), '');
      expect(
        stripWakePhrase('hey freda risk at state and 79th'),
        'risk at state and 79th',
      );
      expect(stripWakePhrase('okay freda nearest camera'), 'nearest camera');
      expect(stripWakePhrase('nearest camera'), isNull);
      expect(containsWakePhrase('um hey freda stop'), isTrue);
      expect(containsWakePhrase('freda'), isFalse);
      // Recognizer variant of Freda wakes on purpose.
      expect(containsWakePhrase('hey frida nearest camera'), isTrue);
      expect(stripWakePhrase('ok frida stop'), 'stop');
      // Old phrases replaced cleanly (2026-12-15).
      expect(containsWakePhrase('hey reduna'), isFalse);
      expect(containsWakePhrase('hey red'), isFalse);
    });

    test('wake near-misses do not wake', () {
      // Whole-token hey+freda sequence is required, so
      // ordinary speech must not trip it.
      expect(containsWakePhrase('already'), isFalse);
      expect(containsWakePhrase('i already told you'), isFalse);
      expect(containsWakePhrase('hey read that'), isFalse);
      expect(containsWakePhrase('red light camera'), isFalse);
      expect(containsWakePhrase('the light is red'), isFalse);
      expect(containsWakePhrase('hey there red'), isFalse);
      expect(containsWakePhrase('hey fred'), isFalse);
      expect(containsWakePhrase('alfreda'), isFalse);
      expect(containsWakePhrase('hey alfreda'), isFalse);
      // Split "free da" wakes only after hey/okay/ok.
      expect(containsWakePhrase('hey free da'), isTrue); // noise split variant
      expect(stripWakePhrase('hey read that'), isNull);
      expect(stripWakePhrase('red light camera risk'), isNull);
    });

    test('unknown rejected, yes/no only when confirming', () {
      expect(
        parseVoiceCommand('play some music').kind,
        VoiceCommandKind.unknown,
      );
      expect(parseVoiceCommand('yes').kind, VoiceCommandKind.unknown);
      expect(
        parseVoiceCommand('yes', awaitingConfirmation: true).kind,
        VoiceCommandKind.confirmYes,
      );
      expect(
        parseVoiceCommand('nope', awaitingConfirmation: true).kind,
        VoiceCommandKind.confirmNo,
      );
    });
  });

  group('camera matching', () {
    final cameras = [
      (cameraId: '1', intersection: 'STATE AND 79TH'),
      (cameraId: '2', intersection: 'CICERO AND I55'),
      (cameraId: '3', intersection: 'COLUMBUS AND ILLINOIS'),
      (cameraId: '4', intersection: 'STATE AND 63RD'),
      (cameraId: '5', intersection: 'ASHLAND AND 79TH'),
    ];

    test('exact and recognizer near-miss match confidently', () {
      final m = matchCameras('state and 79th', cameras);
      expect(m.first.cameraId, '1');
      expect(m.first.score, greaterThanOrEqualTo(kCameraMatchConfident));
      final m2 = matchCameras('sissero and i55', cameras);
      expect(m2.first.cameraId, '2');
    });

    test('one street only is ambiguous (close scores)', () {
      final m = matchCameras('state', cameras);
      expect(m.length, greaterThan(1));
      final margin = m[0].score - m[1].score;
      expect(margin, lessThan(kCameraMatchMargin));
    });

    test('no candidate for unrelated place', () {
      expect(matchCameras('madison and wacker', cameras), isEmpty);
    });
  });

  group('service state machine', () {
    late _FakeEngine engine;
    late _FakeTts tts;
    late _FakeData data;
    late VoiceCommandService service;

    setUp(() {
      engine = _FakeEngine();
      tts = _FakeTts();
      data = _FakeData();
      service = VoiceCommandService(
        engine: engine,
        tts: tts,
        data: data,
        enabled: true,
      );
    });

    tearDown(() => service.dispose());

    test('tap to talk listens, final transcript answers spoken', () async {
      await service.tapToTalk();
      expect(service.phase, VoicePhase.listening);
      expect(engine.commandStarts, 1);
      engine.emit(const VoiceFinal('nearest camera'));
      await pumpEventQueue();
      expect(tts.spoken.last, contains('STATE AND 79TH'));
      expect(tts.spoken.last, contains('metres'));
      expect(service.phase, VoicePhase.idle);
    });

    test('unknown speech gets guidance, never executes', () async {
      await service.execute(const VoiceCommand(VoiceCommandKind.unknown));
      expect(tts.spoken.last, kVoiceUnknownText);
    });

    test('ambiguous camera asks did-you-mean, yes answers', () async {
      await service.execute(
        const VoiceCommand(VoiceCommandKind.riskAt, cameraQuery: 'state'),
      );
      expect(tts.spoken.last, contains('Did you mean'));
      expect(service.phase, VoicePhase.confirming);
      engine.emit(const VoiceFinal('yes'));
      await pumpEventQueue();
      expect(tts.spoken.last, contains('risk today'));
    });

    test('ambiguous camera, no cancels', () async {
      await service.execute(
        const VoiceCommand(VoiceCommandKind.riskAt, cameraQuery: 'state'),
      );
      engine.emit(const VoiceFinal('no'));
      await pumpEventQueue();
      expect(tts.spoken.last, contains('cancelled'));
    });

    test('confident camera answers directly', () async {
      await service.execute(
        const VoiceCommand(
          VoiceCommandKind.riskAt,
          cameraQuery: 'state and 79th',
        ),
      );
      expect(tts.spoken.last, contains('STATE AND 79TH'));
      expect(tts.spoken.last, contains('high risk'));
    });

    test('repeat replays, stop cuts speech', () async {
      await service.execute(const VoiceCommand(VoiceCommandKind.help));
      final help = tts.spoken.last;
      await service.execute(const VoiceCommand(VoiceCommandKind.repeat));
      expect(tts.spoken.last, help);
      await service.execute(const VoiceCommand(VoiceCommandKind.stop));
      expect(tts.stops, greaterThan(0));
      expect(service.phase, VoicePhase.idle);
    });

    test('wake word: trailing command executes, bare wake listens', () async {
      expect(await service.setWakeEnabled(true), isTrue);
      expect(engine.wakeStarts, 1);
      engine.emit(const VoiceWake('nearest camera'));
      await pumpEventQueue();
      expect(tts.spoken.last, contains('STATE AND 79TH'));
      // Wake resumed after the answer.
      expect(engine.wakeStarts, greaterThan(1));
      engine.emit(const VoiceWake(''));
      await pumpEventQueue();
      expect(tts.spoken, contains('Yes?'));
      expect(service.phase, VoicePhase.listening);
    });

    test('wake off by default; disabled tier refuses', () async {
      expect(service.wakeEnabled, isFalse);
      service.enabled = false;
      expect(await service.setWakeEnabled(true), isFalse);
      await service.tapToTalk();
      expect(tts.spoken.last, contains('Exclusive'));
      expect(engine.commandStarts, 0);
    });

    test('recognizer error speaks plain guidance', () async {
      await service.tapToTalk();
      engine.emit(const VoiceInputError('no_match', 'No speech.'));
      await pumpEventQueue();
      expect(tts.spoken.last, contains('did not hear'));
      expect(service.phase, VoicePhase.idle);
    });
  });
}

class _FakeEngine implements VoiceInputEngine {
  final _controller = StreamController<VoiceInputEvent>.broadcast();
  int commandStarts = 0;
  int wakeStarts = 0;
  int wakeStops = 0;

  void emit(VoiceInputEvent e) => _controller.add(e);

  @override
  Stream<VoiceInputEvent> get events => _controller.stream;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool> requestPermission() async => true;
  @override
  Future<bool> startCommand() async {
    commandStarts++;
    return true;
  }

  @override
  Future<void> stopCommand() async {}
  @override
  Future<bool> startWake() async {
    wakeStarts++;
    return true;
  }

  @override
  Future<void> stopWake() async {
    wakeStops++;
  }
}

class _FakeTts implements TtsEngine {
  final List<String> spoken = [];
  int stops = 0;

  @override
  Future<void> speak(String text) async {
    spoken.add(text);
  }

  @override
  Future<void> stop() async {
    stops++;
  }
}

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

class _FakeData implements VoiceDataSource {
  @override
  Future<List<Intersection>> cameras() async => [
    _cam('1', 'STATE AND 79TH', 41.751, -87.624),
    _cam('4', 'STATE AND 63RD', 41.779, -87.624),
    _cam('2', 'CICERO AND I55', 41.809, -87.745),
  ];

  @override
  Future<Prediction> predict(String cameraId) async => Prediction(
    cameraId: cameraId,
    intersection: 'STATE AND 79TH',
    latitude: 41.751,
    longitude: -87.624,
    date: '2026-12-15',
    timestamp: null,
    dailyPrediction: 26.7,
    dailySource: 'model',
    riskScore: 0.76,
    riskLevel: 'HIGH',
    confidence: 0.8,
    reasons: const [],
    hourly: [
      for (var h = 0; h < 24; h++)
        HourlyEntry(
          hour: h,
          predictedViolations: h == 4 ? 0.1 : 1.0,
          band: 'MEDIUM',
          riskScore: 0.03,
          estimate: true,
        ),
    ],
    hourlyEstimateNote: 'estimate',
    hourlyMethod: 'proxy',
    hourlySum: 23.1,
    reconciliationError: 0,
    modelVersion: 2,
    nearestDistanceM: null,
  );

  @override
  Future<({double latitude, double longitude})?> position() async =>
      (latitude: 41.750, longitude: -87.624);

  @override
  List<SavedIntersection> saved() => [
    SavedIntersection(
      cameraId: '1',
      intersection: 'STATE AND 79TH',
      latitude: 41.751,
      longitude: -87.624,
    ),
  ];

  @override
  Future<String> digestText() async => 'Your digest. STATE AND 79TH high.';
}
