// Redunator AI brain, Phase 1 + Phase 2 planning:
// orchestration.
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
import '../api/models.dart';
import '../api/routing.dart';
import 'brain_action.dart';
import 'brain_client.dart';
import 'brain_direct.dart';
import 'brain_executor.dart';
import 'brain_local.dart';
import 'brain_planner.dart';

/// A validated plan ready for readback/confirmation.
class BrainProposal {
  const BrainProposal({
    required this.request,
    required this.actions,
    required this.dropped,
    this.departurePlans = const {},
    this.routePreviews = const {},
    this.routeCheckPreviews = const {},
    this.routeChoices = const [],
    this.routeChoiceAction,
    this.notice,
    this.now,
  });

  final String request;
  final List<BrainAction> actions;
  final List<DroppedBrainAction> dropped;

  /// Phase 2: deterministically computed departure plans by
  /// action index, computed at propose time so the readback
  /// speaks the real plan (departure time, risk comparison,
  /// factors) BEFORE the driver confirms. Confirming sets the
  /// departure alert at the previewed time; refusing sets
  /// nothing — the plan was still heard. The brain never sees
  /// or writes these numbers.
  final Map<int, DeparturePlan> departurePlans;

  /// Route-saving previews by action index, computed at
  /// propose time (geocode + route + crossed cameras) so the
  /// readback speaks the intersections BEFORE confirmation.
  final Map<int, RoutePreview> routePreviews;

  /// Check-route previews (spoken risk + safer alternative).
  final Map<int, RouteCheckPreview> routeCheckPreviews;

  /// A materially safer route is on offer: confirmation is a
  /// safer/original choice (voice or tap), never yes/no and
  /// never a silent swap.
  bool get hasSaferChoice =>
      routePreviews.values.any((r) => r.safer != null) ||
      routeCheckPreviews.values.any((r) => r.safer != null);

  /// Saved-route names the driver must pick from before a
  /// check can run (bare/ambiguous/unknown route ask with
  /// several saved). Non-empty means [actions] is empty and
  /// the voice service speaks this numbered list and shows
  /// tap buttons; picking one re-proposes check_route for
  /// exactly that route. Never a silent guess.
  final List<String> routeChoices;

  /// Action waiting on a [routeChoices] pick, wire format
  /// without 'route' (a watch_route with its spoken
  /// schedule). Null = plain check_route. The pick fills
  /// the route in and re-validates; consequential actions
  /// still confirm by voice/tap before executing.
  final Map<String, Object?>? routeChoiceAction;

  /// Plain spoken outcome with no actions — e.g. a
  /// "report this camera" that could not resolve (no
  /// location, nearest camera too far). Spoken as-is;
  /// nothing was sent or changed.
  final String? notice;

  /// Proposal clock, for spoken day labels in plan readbacks.
  final DateTime? now;

  bool get needsConfirmation =>
      actions.any((a) => a.consequential) || hasSaferChoice;

  /// Spoken numbered list for [routeChoices]. A pending
  /// watch names its schedule in the question, so the
  /// driver hears the departure time/days being kept.
  String routeChoicePrompt() {
    final list = [
      for (var i = 0; i < routeChoices.length; i++)
        '${i + 1}, ${routeChoices[i]}',
    ].join('. ');
    final pending = routeChoiceAction;
    if (pending != null && pending['action'] == 'watch_route') {
      final hour = pending['hour'];
      final minute = pending['minute'];
      final days = pending['weekdays'];
      final when = [
        if (hour is int)
          'leaving ${spokenTime(hour, minute is int ? minute : 0)}',
        if (days is List && days.isNotEmpty)
          'on ${_weekdayListLabel(days.whereType<int>().toList())}',
      ].join(' ');
      return 'Which route should I watch${when.isEmpty ? '' : ', $when'}? '
          '$list. Say the number or the name, or tap it on screen.';
    }
    return 'Which route do you mean? $list. '
        'Say the number or the name, or tap it on screen.';
  }

  static String _weekdayListLabel(List<int> days) {
    final set = days.toSet();
    if (set.length == 7) return 'every day';
    if (set.length == 5 && set.containsAll(const {1, 2, 3, 4, 5})) {
      return 'weekdays';
    }
    if (set.length == 2 && set.containsAll(const {6, 7})) return 'weekends';
    const names = [
      'Mondays',
      'Tuesdays',
      'Wednesdays',
      'Thursdays',
      'Fridays',
      'Saturdays',
      'Sundays',
    ];
    final sorted = [...set]..sort();
    return sorted.map((d) => names[d - 1]).join(', ');
  }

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
    if (actions.isEmpty && notice != null) {
      return notice!;
    }
    if (actions.isEmpty) {
      // A plain no-saved-routes answer stands alone; the
      // generic guidance after it only confuses.
      if (!dropped.any((d) => d.spoken.contains('no saved route'))) {
        parts.add(
          'I could not turn that into a safe action. '
          'Try a direct command, like nearest camera, or say help.',
        );
      }
      return parts.join(' ');
    }
    if (actions.length == 1 &&
        routeCheckPreviews.isNotEmpty &&
        !hasSaferChoice) {
      return parts.join(' '); // executor speaks the check answer
    }
    if (actions.length == 1 &&
        hasSaferChoice &&
        routeCheckPreviews.isNotEmpty) {
      parts.add(routeCheckPreviews.values.first.spoken);
      return parts.join(' ');
    }
    if (actions.length == 1 && !needsConfirmation) {
      // Single read-only answer: no plan ceremony, the executor
      // speaks the answer itself. Dropped-step report (above)
      // still comes first when present.
      return parts.join(' ');
    }
    if (departurePlans.isNotEmpty || routePreviews.isNotEmpty) {
      // Phase 2: speak each computed departure plan in full
      // (one breath each), other steps by description, then
      // one confirmation for the whole proposal.
      for (var i = 0; i < actions.length; i++) {
        final plan = departurePlans[i];
        final route = routePreviews[i];
        if (plan != null) {
          parts.add(plan.spoken(now ?? DateTime.now()));
        } else if (route != null) {
          parts.add(route.spoken());
        } else {
          parts.add('Step ${i + 1}: ${actions[i].describe()}.');
        }
      }
      if (needsConfirmation && routePreviews.isEmpty) {
        parts.add(
          actions.length == 1
              ? 'Say yes to set a departure alert for that '
                    'leaving time, or no to keep just the plan.'
              : 'Say yes to do it, or no to cancel.',
        );
      } else if (needsConfirmation && actions.length > 1) {
        parts.add('Say yes to do it, or no to cancel.');
      }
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
    this.localClientProvider,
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

  /// Phase 3: builds the on-device client for the currently
  /// selected local model (null in tests that never select the
  /// on-device provider). Same propose/validate path as the
  /// API brain — only the source of the raw plan differs.
  final LocalBrainClient? Function()? localClientProvider;
  final BrainExecutor executor;
  final DateTime Function() _now;
  final Duration timeout;

  /// Tier + voice toggle gate, driven from main.dart (Exclusive,
  /// same as voice commands).
  bool enabled = false;

  /// True when the selected provider can actually run: API
  /// needs a model and (usually) a key; on-device needs the
  /// model file downloaded.
  Future<bool> isConfigured() async {
    final config = configProvider();
    if (config.provider == BrainProvider.onDevice) {
      final local = localClientProvider?.call();
      return local != null && await local.isReady();
    }
    if (!config.isUsable) return false;
    if (!config.needsKey) return true;
    return keyStore.hasKey();
  }

  /// Asks the brain for a plan and validates it. Throws
  /// [BrainException] with spoken text on unconfigured /
  /// timeout / provider failure. A plan whose actions were all
  /// dropped is returned (not thrown) so the readback can
  /// report the drops plainly.
  /// True when [request] is a clear route/settings command the
  /// deterministic pre-parser handles — those work even with
  /// no brain configured, and never wait on a model.
  bool hasDirectCommand(String request) {
    final names = host.savedRoutes().map((r) => r.name).toList();
    return parseDirectBrainCommand(request, savedRouteNames: names) != null ||
        parseDirectRouteChoice(request, savedRouteNames: names) != null ||
        parseDirectNearestCameraReport(request) != null;
  }

  /// True when [request] is a clear direct command that only
  /// reads (conditions / route check / camera status) — the
  /// voice service skips low-confidence repeat-back for these.
  bool isReadOnlyDirectCommand(String request) =>
      isReadOnlyDirectCommandText(
        request,
        savedRouteNames: host.savedRoutes().map((r) => r.name).toList(),
      );

  /// Validated check_route proposal for one exact saved
  /// route — the pick from a [BrainProposal.routeChoices]
  /// list, by voice or tap.
  Future<BrainProposal> proposeCheckRoute(String routeName) =>
      proposeRouteChoice(routeName);

  /// Validated proposal for the route picked from a
  /// [BrainProposal.routeChoices] list: the pending action
  /// (a watch_route with its spoken schedule) with the
  /// picked route filled in, or a plain check_route when
  /// there is no pending action. Consequential picks still
  /// confirm by voice/tap in the voice service.
  Future<BrainProposal> proposeRouteChoice(
    String routeName, {
    Map<String, Object?>? pendingAction,
  }) async {
    final cameras = await host.cameras();
    final action = pendingAction == null
        ? {'action': 'check_route', 'route': routeName}
        : {...pendingAction, 'route': routeName};
    final validation = validateBrainPlan(
      [action],
      BrainValidationContext(
        cameras: cameras
            .map((c) => (cameraId: c.cameraId, intersection: c.intersection))
            .toList(),
        savedCameraIds: host.saved().map((s) => s.cameraId).toSet(),
        watchAreaNames: host.watchAreas().map((a) => a.name).toList(),
        savedRouteNames: host.savedRoutes().map((r) => r.name).toList(),
        now: _now(),
      ),
    );
    if (validation.actions.isEmpty) {
      return BrainProposal(
        request: '${action['action']} $routeName',
        actions: validation.actions,
        dropped: validation.dropped,
        now: _now(),
      );
    }
    return _withDeparturePreviews('${action['action']} $routeName', validation);
  }

  /// "Report this camera flashing" -> validated
  /// report_camera for the nearest real camera, or a plain
  /// spoken failure ([BrainProposal.notice]) when there is
  /// no location or the nearest camera is too far to be
  /// "this camera". Position stays on the phone: only the
  /// public camera's id/intersection enter the plan, and
  /// the confirmation readback names that camera before
  /// the driver says yes.
  Future<BrainProposal> _proposeNearestCameraReport(
    String request,
    DirectNearestCameraReport report,
    List<Intersection> cameras,
    BrainValidationContext validationContext,
  ) async {
    BrainProposal fail(String notice) => BrainProposal(
      request: request,
      actions: const [],
      dropped: const [],
      notice: notice,
      now: _now(),
    );
    const sayIntersection =
        'Say the intersection instead, like: report the camera '
        'at State and 79th is flashing.';
    ({double latitude, double longitude})? pos;
    try {
      pos = await host.position();
    } catch (_) {
      pos = null;
    }
    if (pos == null) {
      return fail(
        'I need your location to find this camera, so I did '
        'not send a report. Check location permission. '
        '$sayIntersection',
      );
    }
    Intersection? best;
    var bestM = double.infinity;
    for (final cam in cameras) {
      if (cam.latitude == null || cam.longitude == null) continue;
      final d = RouteService.distanceM(
        LatLngPoint(pos.latitude, pos.longitude),
        LatLngPoint(cam.latitude!, cam.longitude!),
      );
      if (d < bestM) {
        bestM = d;
        best = cam;
      }
    }
    if (best == null) {
      return fail(
        'I could not find a camera near you, so I did not '
        'send a report. $sayIntersection',
      );
    }
    if (bestM > kNearestCameraReportMaxM) {
      final away = bestM >= 1000
          ? '${(bestM / 1000).toStringAsFixed(1)} kilometres'
          : '${bestM.round()} metres';
      return fail(
        'The nearest camera I know is ${best.intersection}, '
        'about $away away. That is too far to call it this '
        'camera, so I did not send a report. $sayIntersection',
      );
    }
    final validation = validateBrainPlan([
      {
        'action': 'report_camera',
        'report_type': report.reportType,
        'camera': best.intersection,
      },
    ], validationContext);
    return _withDeparturePreviews(request, validation);
  }

  Future<BrainProposal> propose(String request) async {
    final config = configProvider();
    // A deictic camera report with an unloadable camera
    // list fails plainly (empty list -> no camera near
    // you, nothing sent) instead of a generic brain error.
    List<Intersection> cameras;
    try {
      cameras = await host.cameras();
    } catch (_) {
      if (parseDirectNearestCameraReport(request) == null) rethrow;
      cameras = const [];
    }
    final saved = host.saved();
    final context = BrainContext(
      nowLabel: _nowLabel(),
      digestTimeLabel: _digestTimeLabel(),
      savedCameraNames: saved.map((s) => s.intersection).toList(),
      watchAreaNames: host.watchAreas().map((a) => a.name).toList(),
      savedRouteNames: host.savedRoutes().map((r) => r.name).toList(),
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
        // The on-device prompt is prefilled token by token on
        // the phone CPU; fewer candidates = a faster think.
        // The validator still checks against the full list.
        limit: config.provider == BrainProvider.onDevice ? 12 : 40,
      ),
    );
    final validationContext = BrainValidationContext(
      cameras: cameras
          .map((c) => (cameraId: c.cameraId, intersection: c.intersection))
          .toList(),
      savedCameraIds: saved.map((s) => s.cameraId).toSet(),
      watchAreaNames: host.watchAreas().map((a) => a.name).toList(),
      savedRouteNames: host.savedRoutes().map((r) => r.name).toList(),
      now: _now(),
    );

    // Deterministic pre-parser first: clear route/settings
    // commands parse instantly on every provider (the tuned
    // Fastest model predates these actions in training —
    // Gabriel's phone, 2026-12-27) and go through the same
    // validator/preview/confirmation as model proposals.
    // A clear refusal ([]) also returns here, so bait never
    // reaches a model that might substitute an action.
    final choice = parseDirectRouteChoice(
      request,
      savedRouteNames: validationContext.savedRouteNames,
    );
    if (choice != null) {
      return BrainProposal(
        request: request,
        actions: const [],
        dropped: const [],
        routeChoices: choice.options,
        routeChoiceAction: choice.pendingAction,
        now: _now(),
      );
    }
    // "Report this camera flashing": resolve "this camera"
    // to the nearest real camera ON THE PHONE. The driver's
    // position is used only for this local distance check —
    // it is never sent; the validated report carries only
    // the public camera, and the confirmation names it.
    // No location / nearest too far fails plainly with
    // nothing sent, never a guess and never the model.
    final nearestReport = parseDirectNearestCameraReport(request);
    if (nearestReport != null) {
      return _proposeNearestCameraReport(
        request,
        nearestReport,
        cameras,
        validationContext,
      );
    }
    final direct = parseDirectBrainCommand(
      request,
      savedRouteNames: validationContext.savedRouteNames,
    );
    if (direct != null) {
      return _withDeparturePreviews(
        request,
        validateBrainPlan(direct, validationContext),
      );
    }

    // One propose function, two sources: the user's API
    // provider or the on-device model. Everything after this
    // point — validation, repair, readback, confirm, undo —
    // is identical, so the safety story cannot drift between
    // providers.
    final Future<String> Function({
      required String request,
      required BrainContext context,
      List<String> repairProblems,
    })
    askBrain;
    if (config.provider == BrainProvider.onDevice) {
      final local = localClientProvider?.call();
      if (local == null) {
        throw const BrainException(
          BrainErrorKind.unconfigured,
          kLocalBrainNotDownloadedText,
        );
      }
      askBrain = local.propose;
    } else {
      final key = await keyStore.readKey();
      final client = OpenAiBrainClient(
        config: config,
        apiKey: key,
        transport: _transport,
        timeout: timeout,
      );
      askBrain = client.propose;
    }

    final first = await _askAndValidate(
      askBrain,
      request,
      context,
      validationContext,
    );
    if (first.dropped.isEmpty && first.actions.isNotEmpty) {
      return _withDeparturePreviews(request, first);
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
        askBrain,
        request,
        context,
        validationContext,
        repairProblems: problems,
      );
      if (repaired.actions.length >= first.actions.length &&
          repaired.actions.isNotEmpty) {
        return await _withDeparturePreviews(request, repaired);
      }
    } on BrainException {
      if (first.actions.isEmpty) rethrow;
      // Keep the usable first plan; its dropped steps are
      // reported in the readback.
    }
    return _withDeparturePreviews(request, first);
  }

  /// Phase 2: compute departure-plan previews for the final
  /// validated plan. A departure step whose plan cannot be
  /// computed (camera gone, no data) is dropped and reported
  /// in the readback like any invalid step — never spoken as
  /// a guessed plan, and its alert is never set.
  Future<BrainProposal> _withDeparturePreviews(
    String request,
    BrainValidation validation,
  ) async {
    final actions = <BrainAction>[];
    final dropped = [...validation.dropped];
    final plans = <int, DeparturePlan>{};
    final routes = <int, RoutePreview>{};
    final checks = <int, RouteCheckPreview>{};
    for (final action in validation.actions) {
      if (action.isSaveRoute) {
        try {
          final preview = await executor.computeRoutePreviewFor(action);
          routes[actions.length] = preview;
          actions.add(action);
        } catch (e) {
          dropped.add(
            DroppedBrainAction(
              label: action.spec.wire,
              reason:
                  'I could not plan a route to '
                  '${action.destinationPlace ?? 'that place'}: '
                  '${_plainRouteError(e)}',
            ),
          );
        }
      } else if (action.kind == BrainActionKind.checkRoute) {
        checks[actions.length] = await executor.computeRouteCheckFor(action);
        actions.add(action);
      } else if (action.isDeparture) {
        try {
          final plan = await executor.computeDeparturePlanFor(action);
          plans[actions.length] = plan;
          actions.add(action);
        } catch (_) {
          dropped.add(
            DroppedBrainAction(
              label: action.spec.wire,
              reason:
                  'I could not load hourly estimates for '
                  '${action.destinationName ?? 'that destination'}',
            ),
          );
        }
      } else {
        actions.add(action);
      }
    }
    return BrainProposal(
      request: request,
      actions: actions,
      dropped: dropped,
      departurePlans: plans,
      routePreviews: routes,
      routeCheckPreviews: checks,
      now: _now(),
    );
  }

  Future<BrainValidation> _askAndValidate(
    Future<String> Function({
      required String request,
      required BrainContext context,
      List<String> repairProblems,
    })
    askBrain,
    String request,
    BrainContext context,
    BrainValidationContext validationContext, {
    List<String> repairProblems = const [],
  }) async {
    final raw = await askBrain(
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
  Future<List<String>> execute(
    BrainProposal proposal, {
    bool useSaferRoute = false,
  }) => executor.executePlan(
    proposal.actions,
    departurePlans: proposal.departurePlans,
    routePreviews: proposal.routePreviews,
    routeCheckPreviews: proposal.routeCheckPreviews,
    useSaferRoute: useSaferRoute,
  );

  static String _plainRouteError(Object e) {
    final text = e.toString();
    for (final prefix in [
      'StateError: ',
      'GeocodingException: ',
      'RoutingException: ',
    ]) {
      if (text.startsWith(prefix)) return text.substring(prefix.length);
    }
    return 'routing is unavailable right now';
  }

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
