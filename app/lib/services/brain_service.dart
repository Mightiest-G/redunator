// Redunator AI brain, Phase 1: orchestration.
//
// One brain request, end to end (Cocoonance planner shape):
//   1. Build the privacy-filtered context from real app state.
//   2. Ask the user's brain for a plan (brain_client.dart).
//   3. Validate every proposed action (brain_action.dart).
//   4. If anything was dropped, ONE repair re-ask naming the
//      problems; whatever is still invalid stays dropped and is
//      reported in the readback — never silently guessed.
//   5. The voice service speaks the readback. Consequential
//      plans wait for a spoken yes; read-only plans answer
//      immediately. Execution and undo live in
//      brain_executor.dart.
//
// Tier gate: Exclusive, same as voice commands and spoken
// alerts. The voice service only routes requests here when
// [enabled] is true; the brain additionally needs the user's
// own provider/key in Settings.
import 'brain_action.dart';
import 'brain_client.dart';
import 'brain_executor.dart';

/// A validated plan ready for readback/confirmation.
class BrainProposal {
  const BrainProposal({
    required this.request,
    required this.actions,
    required this.dropped,
  });

  final String request;
  final List<BrainAction> actions;
  final List<DroppedBrainAction> dropped;

  bool get needsConfirmation => actions.any((a) => a.consequential);
  bool get isEmpty => actions.isEmpty;

  /// Short spoken readback: dropped steps first (plainly), then
  /// the numbered plan, then the confirmation ask. One decision
  /// at a time while driving.
  String readback() {
    final parts = <String>[];
    if (dropped.isNotEmpty) {
      final shown = dropped.take(2).map((d) => d.spoken).join('; ');
      final more = dropped.length > 2 ? '; and ${dropped.length - 2} more' : '';
      parts.add(
        'I dropped ${dropped.length} '
        'step${dropped.length == 1 ? '' : 's'} that '
        '${dropped.length == 1 ? 'was' : 'were'} not valid: '
        '$shown$more.',
      );
    }
    if (actions.isEmpty) {
      parts.add(
        'I could not turn that into a safe action. '
        'Try a direct command, like nearest camera, or say help.',
      );
      return parts.join(' ');
    }
    if (actions.length == 1 && !needsConfirmation) {
      // Single read-only answer: no plan ceremony, the executor
      // speaks the answer itself. Dropped-step report (above)
      // still comes first when present.
      return parts.join(' ');
    }
    final steps = [
      for (var i = 0; i < actions.length; i++)
        'Step ${i + 1}: ${actions[i].describe()}.',
    ].join(' ');
    parts.add(
      'Plan: ${actions.length} step${actions.length == 1 ? '' : 's'}. '
      '$steps',
    );
    if (needsConfirmation) {
      parts.add('Say yes to do it, or no to cancel.');
    }
    return parts.join(' ');
  }
}

class BrainService {
  BrainService({
    required this.host,
    required this.configProvider,
    required this.keyStore,
    this._transport,
    BrainExecutor? executor,
    DateTime Function()? now,
    this.timeout = const Duration(seconds: 20),
  }) : executor = executor ?? BrainExecutor(host: host, now: now),
       _now = now ?? DateTime.now;

  final BrainHost host;

  /// Current non-secret settings (read fresh per request so a
  /// Settings change applies without rewiring).
  final BrainConfig Function() configProvider;
  final BrainKeyStore keyStore;
  final BrainTransport? _transport;
  final BrainExecutor executor;
  final DateTime Function() _now;
  final Duration timeout;

  /// Tier + voice toggle gate, driven from main.dart (Exclusive,
  /// same as voice commands).
  bool enabled = false;

  /// True when a provider, model, and (if needed) key are set.
  Future<bool> isConfigured() async {
    final config = configProvider();
    if (!config.isUsable) return false;
    if (!config.needsKey) return true;
    return keyStore.hasKey();
  }

  /// Asks the brain for a plan and validates it. Throws
  /// [BrainException] with spoken text on unconfigured /
  /// timeout / provider failure. A plan whose actions were all
  /// dropped is returned (not thrown) so the readback can
  /// report the drops plainly.
  Future<BrainProposal> propose(String request) async {
    final config = configProvider();
    final key = await keyStore.readKey();
    final client = OpenAiBrainClient(
      config: config,
      apiKey: key,
      transport: _transport,
      timeout: timeout,
    );
    final cameras = await host.cameras();
    final saved = host.saved();
    final context = BrainContext(
      nowLabel: _nowLabel(),
      digestTimeLabel: _digestTimeLabel(),
      savedCameraNames: saved.map((s) => s.intersection).toList(),
      watchAreaNames: host.watchAreas().map((a) => a.name).toList(),
      candidateCameras: brainCandidateCameras(
        request: request,
        cameras: cameras
            .map(
              (c) => (
                cameraId: c.cameraId,
                intersection: c.intersection,
                band: _now().weekday >= 6
                    ? c.typicalWeekendBand
                    : c.typicalWeekdayBand,
              ),
            )
            .toList(),
        savedCameraIds: saved.map((s) => s.cameraId).toSet(),
      ),
    );
    final validationContext = BrainValidationContext(
      cameras: cameras
          .map((c) => (cameraId: c.cameraId, intersection: c.intersection))
          .toList(),
      savedCameraIds: saved.map((s) => s.cameraId).toSet(),
      watchAreaNames: host.watchAreas().map((a) => a.name).toList(),
    );

    final first = await _askAndValidate(
      client,
      request,
      context,
      validationContext,
    );
    if (first.dropped.isEmpty && first.actions.isNotEmpty) {
      return BrainProposal(
        request: request,
        actions: first.actions,
        dropped: first.dropped,
      );
    }
    // One repair re-ask: name every problem, ask for the full
    // corrected plan. A repair that comes back worse (or fails)
    // never replaces a usable first plan.
    final problems = first.dropped.isEmpty
        ? const [
            'the plan was empty; propose actions from the '
                'vocabulary, or the request cannot be done',
          ]
        : first.dropped.map((d) => d.spoken).toList();
    try {
      final repaired = await _askAndValidate(
        client,
        request,
        context,
        validationContext,
        repairProblems: problems,
      );
      if (repaired.actions.length >= first.actions.length &&
          repaired.actions.isNotEmpty) {
        return BrainProposal(
          request: request,
          actions: repaired.actions,
          dropped: repaired.dropped,
        );
      }
    } on BrainException {
      if (first.actions.isEmpty) rethrow;
      // Keep the usable first plan; its dropped steps are
      // reported in the readback.
    }
    return BrainProposal(
      request: request,
      actions: first.actions,
      dropped: first.dropped,
    );
  }

  Future<BrainValidation> _askAndValidate(
    OpenAiBrainClient client,
    String request,
    BrainContext context,
    BrainValidationContext validationContext, {
    List<String> repairProblems = const [],
  }) async {
    final raw = await client.propose(
      request: request,
      context: context,
      repairProblems: repairProblems,
    );
    try {
      final rawActions = parseBrainPlan(raw);
      return validateBrainPlan(rawActions, validationContext);
    } on FormatException catch (e) {
      // Unparseable = one dropped step with the reason, so the
      // repair re-ask and the readback both name it plainly.
      return BrainValidation(
        actions: const [],
        dropped: [DroppedBrainAction(label: 'the plan', reason: e.message)],
      );
    }
  }

  /// Executes a confirmed (or read-only) proposal. Returns the
  /// spoken result lines.
  Future<List<String>> execute(BrainProposal proposal) =>
      executor.executePlan(proposal.actions);

  /// "Undo that" — works whether or not the brain is configured,
  /// because the log is local.
  Future<String> undoLast() => executor.undoLast();

  String _nowLabel() {
    final now = _now();
    const weekdays = [
      'Monday',
      'Tuesday',
      'Wednesday',
      'Thursday',
      'Friday',
      'Saturday',
      'Sunday',
    ];
    return '${weekdays[now.weekday - 1]} '
        '${now.year}-${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}, '
        '${spokenTime(now.hour, now.minute)} local time';
  }

  String _digestTimeLabel() {
    final time = host.digestTime();
    return spokenTime(time.hour, time.minute);
  }
}
