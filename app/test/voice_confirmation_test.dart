// Voice confirmation popup (Gabriel): brain confirmations and
// ambiguous-camera questions are answerable by tap Yes/No AND
// by voice, exactly one path wins, recognizer failure keeps
// the popup for tap, and no answer within the timeout cancels
// — nothing executes or saves on silence. Headless fakes for
// recognizer, TTS, data, and brain.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/services/brain_action.dart';
import 'package:redunator/services/brain_client.dart';
import 'package:redunator/services/brain_executor.dart';
import 'package:redunator/services/brain_service.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:redunator/services/spoken_alert_service.dart';
import 'package:redunator/services/voice_command_parser.dart';
import 'package:redunator/services/voice_command_service.dart';

void main() {
  late _FakeEngine engine;
  late _FakeTts tts;
  late _FakeBrain brain;
  final services = <VoiceCommandService>[];

  VoiceCommandService makeService({
    Duration confirmationTimeout = const Duration(seconds: 30),
  }) {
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

  /// Drives a brain request to the pending-confirmation state.
  Future<VoiceCommandService> pendingPlan({
    Duration confirmationTimeout = const Duration(seconds: 30),
  }) async {
    final service = makeService(confirmationTimeout: confirmationTimeout);
    await service.execute(
      const VoiceCommand(
        VoiceCommandKind.brainRequest,
        brainRequest: 'save Cicero and I55',
        rawText: 'save Cicero and I55',
      ),
    );
    expect(service.confirmationRequest, isNotNull);
    expect(service.phase, VoicePhase.confirming);
    return service;
  }

  setUp(() {
    engine = _FakeEngine();
    tts = _FakeTts();
    brain = _FakeBrain();
  });

  tearDown(() {
    for (final s in services) {
      s.dispose();
    }
    services.clear();
  });

  test('popup exposes readback body and Yes/No labels', () async {
    final service = await pendingPlan();
    final request = service.confirmationRequest!;
    expect(request.kind, VoiceConfirmationKind.brainPlan);
    expect(request.body, contains('CICERO AND I55'));
    expect(request.body, contains('Say yes or no, or tap'));
    expect(request.readback, request.body);
    expect(request.yesLabel, 'Yes, do it');
    expect(request.noLabel, 'No, cancel');
    expect(request.timeout, const Duration(seconds: 30));
    expect(brain.executions, 0);
  });

  test('tap Yes executes the pending brain plan once', () async {
    final service = await pendingPlan();
    await service.confirmByTap(true);
    expect(brain.executions, 1);
    expect(service.confirmationRequest, isNull);
    expect(tts.spoken.last, contains('Saved CICERO AND I55'));
    // A second tap and a late verbal yes are both no-ops.
    await service.confirmByTap(true);
    engine.emit(const VoiceFinal('yes'));
    await pumpEventQueue();
    expect(brain.executions, 1);
    expect(brain.proposals, 1);
    expect(service.confirmationRequest, isNull);
  });

  test('tap No cancels; verbal yes after tap is a no-op', () async {
    final service = await pendingPlan();
    await service.confirmByTap(false);
    expect(brain.executions, 0);
    expect(service.confirmationRequest, isNull);
    expect(tts.spoken.last, contains('cancelled'));
    engine.emit(const VoiceFinal('yes'));
    await pumpEventQueue();
    expect(brain.executions, 0);
    expect(brain.proposals, 1); // not re-proposed by fallback
    expect(service.confirmationRequest, isNull);
  });

  test('verbal yes still executes (tap is an addition)', () async {
    final service = await pendingPlan();
    engine.emit(const VoiceFinal('yes'));
    await pumpEventQueue();
    expect(brain.executions, 1);
    expect(service.confirmationRequest, isNull);
  });

  test('timeout cancels: no execute, late yes is a no-op', () async {
    final service = await pendingPlan(
      confirmationTimeout: const Duration(milliseconds: 60),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(service.confirmationRequest, isNull);
    expect(brain.executions, 0);
    expect(tts.spoken.last, contains('cancelled'));
    expect(tts.spoken.last, contains('Nothing was done'));
    engine.emit(const VoiceFinal('yes'));
    await pumpEventQueue();
    expect(brain.executions, 0);
    expect(brain.proposals, 1);
    expect(service.confirmationRequest, isNull);
  });

  test('recognizer error while confirming keeps popup for tap', () async {
    final service = await pendingPlan();
    engine.emit(const VoiceInputError('no_match', 'No speech.'));
    await pumpEventQueue();
    // Popup survives the dead verbal path; nothing executed.
    expect(service.confirmationRequest, isNotNull);
    expect(service.phase, VoicePhase.confirming);
    expect(brain.executions, 0);
    expect(tts.spoken.last, contains('Tap your choice'));
    await service.confirmByTap(true);
    expect(brain.executions, 1);
    expect(service.confirmationRequest, isNull);
  });

  test('stop cancels the popup and the plan', () async {
    final service = await pendingPlan();
    engine.emit(const VoiceFinal('stop'));
    await pumpEventQueue();
    expect(service.confirmationRequest, isNull);
    expect(brain.executions, 0);
    await service.confirmByTap(true);
    expect(brain.executions, 0);
  });

  test('tap-to-talk barge-in cancels the popup', () async {
    final service = await pendingPlan();
    await service.tapToTalk();
    expect(service.confirmationRequest, isNull);
    expect(brain.executions, 0);
    expect(service.phase, VoicePhase.idle);
  });

  test('ambiguous camera: tap Yes answers, popup labelled', () async {
    final service = makeService();
    await service.execute(
      const VoiceCommand(VoiceCommandKind.riskAt, cameraQuery: 'state'),
    );
    final request = service.confirmationRequest!;
    expect(request.kind, VoiceConfirmationKind.ambiguousCamera);
    expect(request.body, contains('Did you mean'));
    expect(request.yesLabel, 'Yes, that camera');
    await service.confirmByTap(true);
    expect(service.confirmationRequest, isNull);
    expect(tts.spoken.last, contains('risk today'));
  });

  test('ambiguous camera: tap No cancels, timeout cancels', () async {
    final service = makeService(
      confirmationTimeout: const Duration(milliseconds: 60),
    );
    await service.execute(
      const VoiceCommand(VoiceCommandKind.riskAt, cameraQuery: 'state'),
    );
    expect(service.confirmationRequest, isNotNull);
    await service.confirmByTap(false);
    expect(service.confirmationRequest, isNull);
    expect(tts.spoken.last, contains('cancelled'));

    await service.execute(
      const VoiceCommand(VoiceCommandKind.riskAt, cameraQuery: 'state'),
    );
    expect(service.confirmationRequest, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(service.confirmationRequest, isNull);
    expect(tts.spoken.last, contains('cancelled'));
  });
  test('route choice: spoken list, tap pick checks that route', () async {
    final service = makeService();
    await service.execute(
      const VoiceCommand(
        VoiceCommandKind.brainRequest,
        brainRequest: 'how is my route',
        rawText: 'how is my route',
      ),
    );
    final request = service.confirmationRequest!;
    expect(request.kind, VoiceConfirmationKind.routeChoice);
    expect(request.options, ['Chicago Heights', 'West Pullman']);
    expect(tts.spoken.last, contains('Which route'));
    expect(tts.spoken.last, contains('2, West Pullman'));
    await service.chooseRouteByTap('West Pullman');
    expect(service.confirmationRequest, isNull);
    expect(brain.checkedRoute, 'West Pullman');
    expect(brain.executions, 1);
  });

  test('route choice: verbal number and name pick, yes re-prompts', () async {
    final service = makeService();
    await service.execute(
      const VoiceCommand(
        VoiceCommandKind.brainRequest,
        brainRequest: 'how is my root',
        rawText: 'how is my root',
      ),
    );
    engine.emit(const VoiceFinal('yes'));
    await pumpEventQueue();
    expect(service.confirmationRequest, isNotNull);
    expect(brain.executions, 0);
    engine.emit(const VoiceFinal('two'));
    await pumpEventQueue();
    expect(service.confirmationRequest, isNull);
    expect(brain.checkedRoute, 'West Pullman');
    expect(brain.executions, 1);
  });

  test('route choice: timeout cancels, nothing checked', () async {
    final service = makeService(
      confirmationTimeout: const Duration(milliseconds: 60),
    );
    await service.execute(
      const VoiceCommand(
        VoiceCommandKind.brainRequest,
        brainRequest: 'how is my route',
        rawText: 'how is my route',
      ),
    );
    expect(service.confirmationRequest, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(service.confirmationRequest, isNull);
    expect(brain.checkedRoute, isNull);
    expect(brain.executions, 0);
    expect(tts.spoken.last, contains('cancelled'));
  });
}

class _FakeEngine implements VoiceInputEngine {
  final _controller = StreamController<VoiceInputEvent>.broadcast();
  int commandStarts = 0;
  int commandStops = 0;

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
  Future<void> stopCommand() async {
    commandStops++;
  }

  @override
  Future<bool> startWake() async => true;
  @override
  Future<void> stopWake() async {}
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

/// Brain that always proposes one consequential save and counts
/// executions, so tests prove the plan ran exactly once or not
/// at all.
class _FakeBrain extends BrainService {
  _FakeBrain()
    : super(
        host: _DummyHost(),
        configProvider: () => const BrainConfig(),
        keyStore: MemoryBrainKeyStore(),
      ) {
    enabled = true;
  }

  int proposals = 0;
  int executions = 0;
  String? checkedRoute;

  // The fake host throws on any touch; the deterministic
  // pre-parser check (2026-12-27) reads saved route names
  // from the host, so opt out — fake propose() handles all.
  @override
  bool hasDirectCommand(String request) => false;

  @override
  Future<bool> isConfigured() async => true;

  @override
  Future<BrainProposal> proposeRouteChoice(
    String routeName, {
    Map<String, Object?>? pendingAction,
  }) async {
    checkedRoute = routeName;
    proposals++;
    return BrainProposal(
      request: 'check route $routeName',
      actions: const [
        BrainAction(
          kind: BrainActionKind.checkRoute,
          routeName: 'West Pullman',
        ),
      ],
      dropped: const [],
    );
  }

  @override
  Future<BrainProposal> propose(String request) async {
    proposals++;
    if (request.contains('route') || request.contains('root')) {
      return BrainProposal(
        request: request,
        actions: const [],
        dropped: const [],
        routeChoices: const ['Chicago Heights', 'West Pullman'],
      );
    }
    return BrainProposal(
      request: request,
      actions: const [
        BrainAction(
          kind: BrainActionKind.saveCamera,
          cameraId: '2',
          cameraName: 'CICERO AND I55',
        ),
      ],
      dropped: const [],
    );
  }

  @override
  Future<List<String>> execute(
    BrainProposal proposal, {
    bool useSaferRoute = false,
  }) async {
    executions++;
    return const ['Saved CICERO AND I55.'];
  }
}

class _DummyHost implements BrainHost {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('fake brain never touches the host');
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
    date: '2026-12-27',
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
          predictedViolations: 1.0,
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
  List<SavedIntersection> saved() => const [];

  @override
  Future<String> digestText() async => 'Your digest.';
}
