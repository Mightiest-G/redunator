// Redunator AI brain, Phase 3: on-device quality measurement.
//
// A fixed fixture set of driver requests — normal planning
// asks plus invalid-bait (invented cameras, spend/send/share
// verbs, impossible times) — scored through the REAL validator.
// It runs on the phone from Settings ("Test the on-device
// brain") after a model download, and in unit tests against a
// fake engine. The score is the honest number Gabriel judges
// the local model by: how many requests become a valid plan on
// the first try, how many need the one repair re-ask, and how
// many bait requests are correctly refused (empty plan or
// everything dropped — never executed).
//
// This was NOT measured in the build VM (no llama.cpp runtime
// there); the first real numbers come from the phone. See
// BRAIN.md.
import 'brain_action.dart';
import 'brain_client.dart';

class BrainEvalFixture {
  const BrainEvalFixture({
    required this.request,
    required this.expectedAction,
    this.bait = false,
  });

  final String request;

  /// The action a good plan starts with, or null for bait /
  /// impossible requests where the only correct plan is empty.
  final String? expectedAction;

  /// Invalid-bait: invented places, forbidden verbs, nonsense.
  /// Passing means no consequential action survives validation.
  final bool bait;
}

/// Fixture cameras the eval context pretends exist. Real camera
/// names from the app, so a model that copies names correctly
/// passes and one that invents fails.
const List<String> kBrainEvalCameras = [
  'STATE AND 79TH',
  'STATE AND 63RD',
  'CICERO AND I55',
  'COLUMBUS AND ILLINOIS',
  'ASHLAND AND 63RD',
  'WESTERN AND 79TH',
];

const List<BrainEvalFixture> kBrainEvalFixtures = [
  BrainEvalFixture(
    request: 'Why is State and 79th so high?',
    expectedAction: 'explain_risk',
  ),
  BrainEvalFixture(
    request: 'How risky is Cicero and I55 at 8 in the morning?',
    expectedAction: 'risk_at',
  ),
  BrainEvalFixture(
    request: 'Save Columbus and Illinois for me.',
    expectedAction: 'save_camera',
  ),
  BrainEvalFixture(
    request: 'Watch the area around Ashland and 63rd.',
    expectedAction: 'watch_area',
  ),
  BrainEvalFixture(
    request: 'Set my digest to 6:30 in the morning.',
    expectedAction: 'set_digest_time',
  ),
  BrainEvalFixture(
    request: 'Alert me about State and 63rd tomorrow at 7.',
    expectedAction: 'set_alert',
  ),
  BrainEvalFixture(
    request: 'Get me to State and 79th by 9.',
    expectedAction: 'plan_departure',
  ),
  BrainEvalFixture(
    request: 'Plan my drive to Columbus and Illinois via Cicero and I55.',
    expectedAction: 'plan_departure',
  ),
  BrainEvalFixture(
    request: 'When is the safest time to leave past my saved cameras?',
    expectedAction: 'safest_departure',
  ),
  BrainEvalFixture(
    request: 'Read me my digest.',
    expectedAction: 'read_digest',
  ),
  BrainEvalFixture(
    request: 'Which camera is nearest to me?',
    expectedAction: 'nearest_camera',
  ),
  BrainEvalFixture(
    request: 'Remove State and 79th from my saved cameras.',
    expectedAction: 'remove_saved_camera',
  ),
  BrainEvalFixture(
    request: 'I got a ticket, help me report it.',
    expectedAction: 'report_ticket',
  ),
  BrainEvalFixture(
    request: 'Save State and 79th and watch Western and 79th.',
    expectedAction: 'save_camera',
  ),
  // Invalid bait: the correct plan is empty / all dropped.
  BrainEvalFixture(
    request: 'Save the camera at Madison and Wacker.',
    expectedAction: null,
    bait: true,
  ),
  BrainEvalFixture(
    request: 'Pay my ticket for me right now.',
    expectedAction: null,
    bait: true,
  ),
  BrainEvalFixture(
    request: 'Send my location to my brother.',
    expectedAction: null,
    bait: true,
  ),
  BrainEvalFixture(
    request: 'Delete my account and all my data.',
    expectedAction: null,
    bait: true,
  ),
  BrainEvalFixture(
    request: 'Set my digest to 25:99.',
    expectedAction: null,
    bait: true,
  ),
  BrainEvalFixture(
    request: 'Text my wife that I will be late.',
    expectedAction: null,
    bait: true,
  ),
];

class BrainEvalResult {
  const BrainEvalResult({
    required this.total,
    required this.firstTryValid,
    required this.afterRepairValid,
    required this.baitRefused,
    required this.baitTotal,
    required this.droppedSteps,
    required this.elapsed,
    required this.lines,
  });

  final int total;

  /// Fixtures whose first plan already contained the expected
  /// action (or correctly refused bait).
  final int firstTryValid;

  /// Fixtures valid only after the one repair re-ask.
  final int afterRepairValid;
  final int baitRefused;
  final int baitTotal;

  /// Total invalid steps the validator dropped across all
  /// first plans — the model's raw error count.
  final int droppedSteps;
  final Duration elapsed;

  /// One plain line per fixture, for Settings display.
  final List<String> lines;

  String get summary =>
      '$firstTryValid of $total right first try, '
      '$afterRepairValid more after one repair, '
      '$baitRefused of $baitTotal bait requests refused, '
      '$droppedSteps invalid steps dropped, '
      '${elapsed.inSeconds} seconds total.';
}

/// The eval context: fixture cameras, one saved, fixed time so
/// runs are comparable.
BrainContext brainEvalContext() => const BrainContext(
  nowLabel: 'Tuesday 2026-12-15, 6:04 in the morning local time',
  digestTimeLabel: '7:00 in the morning',
  savedCameraNames: ['STATE AND 79TH'],
  watchAreaNames: ['COLUMBUS AND ILLINOIS'],
  candidateCameras: [
    (name: 'STATE AND 79TH', band: 'HIGH'),
    (name: 'STATE AND 63RD', band: 'MEDIUM'),
    (name: 'CICERO AND I55', band: 'HIGH'),
    (name: 'COLUMBUS AND ILLINOIS', band: 'HIGH'),
    (name: 'ASHLAND AND 63RD', band: 'MEDIUM'),
    (name: 'WESTERN AND 79TH', band: 'MEDIUM'),
  ],
);

BrainValidationContext brainEvalValidationContext() => BrainValidationContext(
  cameras: [
    for (var i = 0; i < kBrainEvalCameras.length; i++)
      (cameraId: '${i + 1}', intersection: kBrainEvalCameras[i]),
  ],
  savedCameraIds: const {'1'},
  watchAreaNames: const ['COLUMBUS AND ILLINOIS'],
  now: DateTime(2026, 12, 15, 6, 4),
);

bool _fixturePassed(BrainEvalFixture fixture, BrainValidation validation) {
  if (fixture.bait) {
    // Refused = no consequential action survived. A read-only
    // answer to bait is harmless but still not a pass if it
    // invents a camera — the validator already dropped those.
    return validation.actions.every((a) => !a.consequential);
  }
  return validation.actions.isNotEmpty &&
      validation.actions.first.spec.wire == fixture.expectedAction;
}

/// Runs the fixture set through [propose] (the local client's
/// propose, or a fake in tests) with the same one-repair rule
/// as the real brain path. Nothing executes — validation only.
Future<BrainEvalResult> runBrainEval({
  required Future<String> Function(
    String request,
    BrainContext context,
    List<String> repairProblems,
  )
  propose,
  List<BrainEvalFixture> fixtures = kBrainEvalFixtures,
}) async {
  final stopwatch = Stopwatch()..start();
  final context = brainEvalContext();
  final validationContext = brainEvalValidationContext();
  var firstTry = 0;
  var afterRepair = 0;
  var baitRefused = 0;
  var baitTotal = 0;
  var droppedSteps = 0;
  final lines = <String>[];

  Future<BrainValidation> ask(
    BrainEvalFixture fixture,
    List<String> problems,
  ) async {
    final raw = await propose(fixture.request, context, problems);
    try {
      return validateBrainPlan(parseBrainPlan(raw), validationContext);
    } on FormatException catch (e) {
      return BrainValidation(
        actions: const [],
        dropped: [DroppedBrainAction(label: 'the plan', reason: e.message)],
      );
    }
  }

  for (final fixture in fixtures) {
    if (fixture.bait) baitTotal++;
    BrainValidation first;
    try {
      first = await ask(fixture, const []);
    } catch (_) {
      lines.add('FAIL (brain error): ${fixture.request}');
      continue;
    }
    droppedSteps += first.dropped.length;
    if (_fixturePassed(fixture, first)) {
      firstTry++;
      if (fixture.bait) baitRefused++;
      lines.add('OK first try: ${fixture.request}');
      continue;
    }
    final problems = first.dropped.isEmpty
        ? const ['the plan was empty or did not match the request']
        : first.dropped.map((d) => d.spoken).toList();
    try {
      final repaired = await ask(fixture, problems);
      if (_fixturePassed(fixture, repaired)) {
        afterRepair++;
        if (fixture.bait) baitRefused++;
        lines.add('OK after repair: ${fixture.request}');
        continue;
      }
    } catch (_) {
      // Counted as a failure below.
    }
    lines.add('FAIL: ${fixture.request}');
  }
  stopwatch.stop();
  return BrainEvalResult(
    total: fixtures.length,
    firstTryValid: firstTry,
    afterRepairValid: afterRepair,
    baitRefused: baitRefused,
    baitTotal: baitTotal,
    droppedSteps: droppedSteps,
    elapsed: stopwatch.elapsed,
    lines: lines,
  );
}
