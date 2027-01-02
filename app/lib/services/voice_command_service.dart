// Hands-free voice commands (Exclusive, 2026-12-15).
//
// Gabriel approved: tap-to-talk button AND wake word "hey Freda",
// on-device only — NO Fish Audio, no cloud speech, no paid APIs.
// Speech-to-text is Android's on-device SpeechRecognizer (native
// side: VoiceInput.kt, offline-preferred); speech out is the
// device TTS voice already used by spoken alerts.
//
// Safety shape (Cocoonance philosophy): recognizer text goes
// through voice_command_parser.dart and only the fixed command
// shapes execute. Ambiguous camera names ask "did you mean…?" and
// wait for yes/no. Unknown speech gets spoken guidance. Answers
// are short. Audio is never recorded or stored; transcripts exist
// only long enough to parse.
//
// Wake word honesty: Android gives ordinary apps no always-on
// keyword-spotting API (that is reserved for system assistants),
// and background microphone access is restricted. The viable
// shape, built here: an opt-in foreground service (persistent
// notification, microphone type) running short on-device
// recognizer sessions in a loop while enabled, discarding every
// transcript that does not contain the wake phrase. It is OFF by
// default, costs battery while on, and can false-accept or miss
// in car noise — Settings says all of this before the toggle.
// See VOICE_COMMANDS.md.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../api/models.dart';
import 'brain_client.dart';
import 'brain_direct.dart';
import 'brain_service.dart';
import 'route_risk.dart';
import 'saved_service.dart';
import 'spoken_alert_service.dart';
import 'voice_command_parser.dart';
import 'voice_hearing.dart';

/// Events from the native recognizer.
sealed class VoiceInputEvent {
  const VoiceInputEvent();
}

class VoicePartial extends VoiceInputEvent {
  const VoicePartial(this.text);
  final String text;
}

class VoiceFinal extends VoiceInputEvent {
  const VoiceFinal(
    this.text, {
    this.alternatives = const [],
    this.confidence,
    this.ambientRmsDb,
    this.engine = 'android',
  });
  final String text;

  /// All recognizer alternatives (best first) with confidence.
  final List<VoiceTranscriptCandidate> alternatives;
  final double? confidence;

  /// Pre-speech RMS level from the recognizer, when reported:
  /// a rough ambient-noise gauge for repeat-back decisions.
  final double? ambientRmsDb;

  /// Which recognizer produced this: 'android' | 'whisper'
  /// (A/B calibration log; no transcript is logged).
  final String engine;
}

class VoiceInputError extends VoiceInputEvent {
  const VoiceInputError(this.code, this.message);
  final String code;
  final String message;
}

/// The wake phrase was heard. [trailingCommand] is whatever followed
/// it in the same utterance ("hey Freda, nearest camera"), or
/// empty when the driver only said the wake phrase.
class VoiceWake extends VoiceInputEvent {
  const VoiceWake(this.trailingCommand, {this.confidence});
  final String trailingCommand;
  final double? confidence;
}

/// Early stop/yes/no heard in partial results (barge-in).
class VoiceBarge extends VoiceInputEvent {
  const VoiceBarge(
    this.word, {
    this.category,
    this.isExact = false,
    this.confidence,
    this.elapsedMs,
  });
  final String word;
  final String? category;
  final bool isExact;
  final double? confidence;
  final int? elapsedMs;
}

/// Optional engine seam: pause wake loop while Freda speaks
/// (recognizer owns mic, AEC cannot attach; this stops self-hear).
abstract class VoiceSpeakingSink {
  Future<void> setSpeaking(bool speaking);
}

class VoiceListeningChanged extends VoiceInputEvent {
  const VoiceListeningChanged(this.listening);
  final bool listening;
}

/// Seam over the native recognizer so tests use a fake.
abstract class VoiceInputEngine {
  Stream<VoiceInputEvent> get events;

  /// True when an on-device recognizer exists on this phone.
  Future<bool> isAvailable();

  /// Mic permission: true when granted (asks if needed).
  Future<bool> requestPermission();

  /// One command session: listen until final transcript or error.
  Future<bool> startCommand();

  /// Stop any command session.
  Future<void> stopCommand();

  /// Start the wake-word foreground service loop.
  Future<bool> startWake();

  /// Stop the wake-word loop and its foreground service.
  Future<void> stopWake();
}

/// Production engine: MethodChannel + EventChannel to VoiceInput.kt.
/// Also the biasing-phrase sink: Dart builds screen-context
/// phrases (voice_hearing.dart) and pushes them here for the
/// native recognizer's biasing strings. A native side that
/// does not handle the call yet just ignores it (caught).
class PlatformVoiceInputEngine
    implements VoiceInputEngine, VoiceBiasingPhraseSink, VoiceSpeakingSink {
  PlatformVoiceInputEngine({
    MethodChannel? methods,
    EventChannel? eventsChannel,
  }) : _methods = methods ?? const MethodChannel('redunator/voice'),
       _eventsChannel =
           eventsChannel ?? const EventChannel('redunator/voice_events');

  List<String> _biasing = const [];
  String? _noiseProfile;
  final MethodChannel _methods;
  final EventChannel _eventsChannel;
  Stream<VoiceInputEvent>? _events;

  @override
  Stream<VoiceInputEvent> get events {
    return _events ??= _eventsChannel.receiveBroadcastStream().map((raw) {
      final m = (raw as Map).cast<String, dynamic>();
      switch (m['type']) {
        case 'partial':
          return VoicePartial((m['text'] ?? '').toString());
        case 'final':
          final alts = <VoiceTranscriptCandidate>[];
          final rawAlts = m['alternatives'];
          if (rawAlts is List) {
            for (final a in rawAlts) {
              if (a is Map) {
                final conf = a['confidence'];
                alts.add(
                  VoiceTranscriptCandidate(
                    (a['text'] ?? '').toString(),
                    confidence: conf is num && conf >= 0
                        ? conf.toDouble()
                        : null,
                  ),
                );
              }
            }
          }
          final conf = m['confidence'];
          final rms = m['ambientRmsDb'];
          return VoiceFinal(
            (m['text'] ?? '').toString(),
            alternatives: alts,
            confidence: conf is num && conf >= 0 ? conf.toDouble() : null,
            ambientRmsDb: rms is num ? rms.toDouble() : null,
          );
        case 'wake':
          final wconf = m['confidence'];
          return VoiceWake(
            (m['text'] ?? '').toString(),
            confidence: wconf is num && wconf >= 0 ? wconf.toDouble() : null,
          );
        case 'barge':
          final bconf = m['confidence'];
          final elapsed = m['elapsedMs'];
          return VoiceBarge(
            (m['word'] ?? '').toString(),
            category: m['category']?.toString(),
            isExact: m['isExact'] == true,
            confidence: bconf is num && bconf >= 0 ? bconf.toDouble() : null,
            elapsedMs: elapsed is num ? elapsed.toInt() : null,
          );
        case 'listening':
          return VoiceListeningChanged(m['listening'] == true);
        default:
          return VoiceInputError(
            (m['code'] ?? 'unknown').toString(),
            (m['message'] ?? 'Voice input error.').toString(),
          );
      }
    });
  }

  Future<bool> _callBool(String method) async {
    try {
      return await _methods.invokeMethod<bool>(method) ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isAvailable() => _callBool('isAvailable');

  @override
  Future<bool> requestPermission() => _callBool('requestPermission');

  Map<String, Object?> get _startArgs => {
    if (_biasing.isNotEmpty) 'biasingStrings': _biasing,
    if (_noiseProfile != null) 'noiseProfile': _noiseProfile,
  };

  @override
  Future<bool> startCommand() async {
    try {
      return await _methods.invokeMethod<bool>('startCommand', _startArgs) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> setSpeaking(bool speaking) async {
    try {
      await _methods.invokeMethod<void>('setSpeaking', {'speaking': speaking});
    } catch (_) {}
  }

  @override
  Future<void> stopCommand() async {
    try {
      await _methods.invokeMethod<void>('stopCommand');
    } catch (_) {}
  }

  @override
  Future<void> setBiasingPhrases(
    List<String> phrases, {
    String? noiseProfile,
  }) async {
    // Stored and passed as startCommand/startWake args, which
    // is the native contract (VoiceInput.kt).
    _biasing = phrases;
    if (noiseProfile != null) _noiseProfile = noiseProfile;
  }

  @override
  Future<bool> startWake() async {
    try {
      return await _methods.invokeMethod<bool>('startWake', _startArgs) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> stopWake() async {
    try {
      await _methods.invokeMethod<void>('stopWake');
    } catch (_) {}
  }
}

/// Data the executor needs, injected so tests fake it. Production
/// wiring lives in main.dart (backend client + saved + location).
abstract class VoiceDataSource {
  Future<List<Intersection>> cameras();
  Future<Prediction> predict(String cameraId);
  Future<({double latitude, double longitude})?> position();
  List<SavedIntersection> saved();
  Future<String> digestText();
}

enum VoicePhase { idle, listening, thinking, speaking, confirming }

/// What a pending yes/no decision is about.
enum VoiceConfirmationKind {
  brainPlan,
  ambiguousCamera,
  routeChoice,
  heardCommand,
}

/// A pending yes/no decision, shown as a tap Yes/No popup in
/// main.dart AND answerable by voice ("yes"/"no") — Gabriel's
/// rule: confirmation/decline must work both ways, because a
/// screen-reader user may not reach the buttons before the
/// recognizer times out, and a driver may not be heard in car
/// noise. [body] is the readback text, shown verbatim in the
/// popup so what is tapped is exactly what was spoken.
/// No answer within [timeout] resolves as No: nothing executes
/// or saves on silence.
class VoiceConfirmationRequest {
  const VoiceConfirmationRequest({
    required this.kind,
    required this.title,
    required this.body,
    required this.yesLabel,
    required this.noLabel,
    required this.timeout,
    this.options = const [],
  });

  final VoiceConfirmationKind kind;
  final String title;

  /// Readback shown in the popup (plus the say/tap instruction).
  final String body;
  final String yesLabel;
  final String noLabel;

  /// How long the driver has to answer once the readback has
  /// finished and the service is listening for yes/no.
  final Duration timeout;

  /// Route-choice list (kind routeChoice): one tap button
  /// per saved route, numbered as spoken. Empty for yes/no.
  final List<String> options;

  /// The readback text (alias of [body]).
  String get readback => body;
}

class VoiceCommandService extends ChangeNotifier {
  VoiceCommandService({
    required this._engine,
    required this._tts,
    required this._data,
    this.onReportTicket,
    this.enabled = false,
    this.brain,
    this.confirmationTimeout = const Duration(seconds: 30),
    VoiceHearingStore? hearing,
    DateTime Function()? now,
  }) : hearing = hearing ?? VoiceHearingStore(),
       _now = now ?? DateTime.now {
    _sub = _engine.events.listen(_onEvent);
    // Learned lexicon + calibration log, on-device only.
    // Fire-and-forget: voice works before it lands, and the
    // store merges instead of clobbering anything learned
    // meanwhile.
    unawaited(this.hearing.load());
  }

  /// Hearing improvements (voice_hearing.dart): personal
  /// lexicon, noise profiles, calibration log. Injectable
  /// for tests; local-only persistence, nothing uploaded.
  final VoiceHearingStore hearing;

  final DateTime Function() _now;

  /// AI brain (Phase 1, Exclusive): planning/explaining/multi-
  /// step requests and the deterministic "undo that" log. Null
  /// in tests that only cover deterministic commands; brain
  /// requests then get plain setup guidance, never silence.
  /// Deterministic commands never touch the brain.
  final BrainService? brain;

  final VoiceInputEngine _engine;
  final TtsEngine _tts;
  final VoiceDataSource _data;

  /// Opens the "I got a ticket" screen. Null queues the intent
  /// (spoken guidance only).
  final void Function()? onReportTicket;

  /// Tier gate: Exclusive, same as spoken alerts. Driven from
  /// main.dart off SubscriptionService.isExclusive.
  bool enabled;

  /// Answer window for a confirmation popup, counted from when
  /// the readback finishes and yes/no listening starts (the
  /// driver gets the full window to decide, not whatever is
  /// left after a long plan readback). Expiry resolves as No.
  /// Injectable for tests.
  final Duration confirmationTimeout;

  VoicePhase _phase = VoicePhase.idle;
  VoicePhase get phase => _phase;

  bool _wakeEnabled = false;
  bool get wakeEnabled => _wakeEnabled;

  String _lastSpoken = '';
  String get lastSpoken => _lastSpoken;

  String _lastHeard = '';
  String get lastHeard => _lastHeard;

  CameraMatch? _pendingMatch;

  /// Validated brain plan waiting for yes/no. Mutually
  /// exclusive with [_pendingMatch].
  BrainProposal? _pendingBrainPlan;

  /// Saved-route names awaiting a pick (routeChoice popup).
  List<String>? _pendingRouteChoices;

  /// Action waiting on that pick (watch_route + spoken
  /// schedule), or null for a plain route check.
  Map<String, Object?>? _pendingRouteChoiceAction;

  /// Pending plan offers a safer route: answer is safer /
  /// original / cancel (voice or tap), never a bare yes.
  bool _pendingSaferChoice = false;

  /// Low-confidence transcript awaiting repeat-back yes/no.
  /// This is the effective (post-lexicon) words Freda read
  /// back; [_pendingHeardOriginal] is what the recognizer
  /// actually returned, kept so a yes teaches the lexicon
  /// original -> effective and a no un-teaches it.
  String? _pendingHeardCommand;
  String? _pendingHeardOriginal;
  double? _pendingHeardConfidence;

  /// A repeat-back the driver just rejected with an explicit
  /// no. If the next command (within a minute) parses as a
  /// known command, it is the correction: the lexicon learns
  /// rejected hearing -> corrected words. Silence/timeout
  /// never sets this — only an explicit no is a correction
  /// signal.
  ({String rejected, DateTime at})? _correctionCandidate;

  /// When Freda last started speaking, for the echo guard's
  /// time window.
  DateTime? _lastSpokenAt;

  final VoiceEchoGuard _echoGuard = const VoiceEchoGuard();

  /// Screen context for biasing phrases, supplied by the UI
  /// layer via [setScreenContext]. Pending-decision state is
  /// layered on top at build time from the live popup.
  VoiceScreenContext _screenContext = const VoiceScreenContext();

  /// Current ambient-noise profile from recent RMS history.
  VoiceNoiseProfile get noiseProfile => hearing.noise.profile(at: _now());

  /// Repeat-back bars for the current noise profile.
  VoiceHearingThresholds get hearingThresholds =>
      VoiceHearingThresholds.forProfile(noiseProfile);

  /// Privacy-safe calibration summary counts (kind|bucket|
  /// ambient|outcome). No transcripts, no locations.
  Map<String, int> calibrationSummary() => hearing.calibration.summaryCounts();

  /// Biasing phrases for the recognizer, built from screen
  /// context + pending decision + learned intended phrases.
  /// Exposed for the engine (pushed before each listen) and
  /// for tests/settings display.
  List<String> get biasingPhrases {
    final pending = _confirmationRequest;
    final decision = pending == null
        ? VoicePendingDecision.none
        : _pendingRouteChoices != null
        ? VoicePendingDecision.routeChoice
        : _pendingSaferChoice
        ? VoicePendingDecision.saferChoice
        : VoicePendingDecision.yesNo;
    return buildVoiceBiasingPhrases(
      _screenContext.copyWith(
        pendingDecision: decision,
        pendingOptions: _pendingRouteChoices ?? const [],
      ),
      lexiconPhrases: hearing.lexicon.entries.map((e) => e.intended),
    );
  }

  /// UI layer reports where the driver is (tab, saved route
  /// and camera names) so biasing follows the screen.
  void setScreenContext({
    String? currentTab,
    List<String>? savedRouteNames,
    List<String>? savedCameraNames,
  }) {
    _screenContext = _screenContext.copyWith(
      currentTab: currentTab,
      savedRouteNames: savedRouteNames,
      savedCameraNames: savedCameraNames,
    );
    unawaited(_pushBiasingPhrases());
  }

  Future<void> _pushBiasingPhrases() async {
    final engine = _engine;
    if (engine is VoiceBiasingPhraseSink) {
      await (engine as VoiceBiasingPhraseSink).setBiasingPhrases(
        biasingPhrases,
        noiseProfile: noiseProfile.name,
      );
    }
  }

  void _logHearing({
    required String kind,
    required double? confidence,
    required VoiceHearingOutcome outcome,
    String engine = 'android',
  }) {
    hearing.calibration.record(
      kind: kind,
      confidence: confidence,
      ambient: noiseProfile,
      outcome: outcome,
      engine: engine,
      at: _now(),
    );
    unawaited(hearing.save());
  }

  /// Consecutive very-low-confidence "yes" answers to the
  /// current confirmation. The first re-prompts once; the
  /// second is accepted — two independent hearings of yes
  /// after an explicit re-prompt is strong evidence, and
  /// without this escape a driver whose yes always scores
  /// low loops forever (Gabriel, 2027-01-01). Reset whenever
  /// a confirmation begins or resolves.
  int _unsureYesCount = 0;

  /// The pending yes/no decision, or null. Non-null is the
  /// single source of truth for "popup showing": main.dart
  /// renders it, and verbal yes/no, tap Yes/No, timeout, and
  /// stop/barge-in all resolve through one claim on it (see
  /// [_resolveConfirmation]), so exactly one of them wins.
  VoiceConfirmationRequest? _confirmationRequest;
  VoiceConfirmationRequest? get confirmationRequest => _confirmationRequest;

  Timer? _confirmationTimer;

  /// Bumped when speech is cut (barge-in / tap during readback)
  /// so the cut utterance's completion cannot stomp the phase
  /// of whatever replaced it.
  int _speechGeneration = 0;

  /// Bumped when the driver barges in during brain thinking, so
  /// a late brain answer is dropped instead of spoken.
  int _brainGeneration = 0;
  StreamSubscription<VoiceInputEvent>? _sub;
  bool _disposed = false;

  void _setPhase(VoicePhase p) {
    _phase = p;
    if (!_disposed) notifyListeners();
  }

  /// Shows the confirmation popup for [request] and stashes the
  /// pending brain plan / camera match it decides. The answer
  /// timer is armed later, when the readback finishes and
  /// yes/no listening starts ([_armConfirmationTimer]).
  void _beginConfirmation(
    VoiceConfirmationRequest request, {
    BrainProposal? plan,
    CameraMatch? match,
    List<String>? routeChoices,
    Map<String, Object?>? routeChoiceAction,
    bool saferChoice = false,
    String? heardCommand,
    String? heardOriginal,
    double? heardConfidence,
  }) {
    _confirmationTimer?.cancel();
    _confirmationTimer = null;
    _pendingSaferChoice = saferChoice;
    _pendingBrainPlan = plan;
    _pendingMatch = match;
    _pendingRouteChoices = routeChoices;
    _pendingRouteChoiceAction = routeChoiceAction;
    _pendingHeardCommand = heardCommand;
    _pendingHeardOriginal = heardOriginal;
    _pendingHeardConfidence = heardConfidence;
    _unsureYesCount = 0;
    _confirmationRequest = request;
    if (!_disposed) notifyListeners();
  }

  /// Starts the no-answer countdown (once per request; a
  /// recognizer error or a re-prompt does not extend it).
  /// Expiry is a No: the plan/match is dropped, never executed.
  void _armConfirmationTimer() {
    if (_confirmationRequest == null) return;
    if (_confirmationTimer?.isActive ?? false) return;
    _confirmationTimer = Timer(confirmationTimeout, () {
      unawaited(_resolveConfirmation(false, timedOut: true));
    });
  }

  /// Tap path for the popup's Yes/No buttons. Races verbal
  /// yes/no, the timeout, and stop/barge-in through the same
  /// single claim in [_resolveConfirmation]: the first one
  /// wins, the rest are no-ops. Safe to call with no popup up.
  Future<void> confirmByTap(bool yes) => _resolveConfirmation(yes);

  /// Tap path for a route-choice button. Same single claim
  /// as verbal pick / timeout / stop: first answer wins.
  Future<void> chooseRouteByTap(String routeName) {
    if (_pendingSaferChoice) {
      return chooseSaferByTap(routeName.contains('safer'));
    }
    return _resolveRouteChoice(routeName);
  }

  Future<bool> _resolveRouteChoice(String routeName) async {
    final choices = _pendingRouteChoices;
    if (_confirmationRequest == null || choices == null) return false;
    if (!choices.contains(routeName)) return false;
    final pendingAction = _pendingRouteChoiceAction;
    _confirmationRequest = null;
    _confirmationTimer?.cancel();
    _confirmationTimer = null;
    _pendingRouteChoices = null;
    _pendingRouteChoiceAction = null;
    _pendingSaferChoice = false;
    _pendingHeardCommand = null;
    _pendingHeardOriginal = null;
    _pendingHeardConfidence = null;
    _unsureYesCount = 0;
    _pendingBrainPlan = null;
    _pendingMatch = null;
    _speechGeneration++;
    if (!_disposed) notifyListeners();
    await _engine.stopCommand();
    if (_phase == VoicePhase.speaking) await _tts.stop();
    final brainService = brain;
    if (brainService == null) {
      await _speak(kVoiceUnknownText);
    } else {
      final proposal = await brainService.proposeRouteChoice(
        routeName,
        pendingAction: pendingAction,
      );
      if (proposal.needsConfirmation && !proposal.isEmpty) {
        // A safer-route offer asks safer/original; any other
        // consequential pick (a watch with its schedule)
        // confirms yes/no, readback naming route + schedule.
        // Nothing executes on the pick alone.
        final readback = proposal.readback();
        final safer = proposal.hasSaferChoice;
        _beginConfirmation(
          VoiceConfirmationRequest(
            kind: VoiceConfirmationKind.brainPlan,
            title: safer ? 'Safer route found' : 'Confirm: do this plan?',
            body: safer
                ? '$readback\n\nSay safer or original, or tap a button '
                      'below. No answer cancels — nothing is changed.'
                : '$readback\n\nSay yes or no, or tap a button below. '
                      'No answer cancels — nothing is done.',
            yesLabel: 'Yes, do it',
            noLabel: 'No, cancel',
            timeout: confirmationTimeout,
            options: safer
                ? const ['Save safer route', 'Keep original route']
                : const [],
          ),
          plan: proposal,
          saferChoice: safer,
        );
        await _speak(readback);
        if (_confirmationRequest != null && _pendingBrainPlan == proposal) {
          await _listen(confirming: true);
        }
        return true;
      }
      final readback = proposal.readback();
      if (readback.isNotEmpty) await _speak(readback);
      if (!proposal.isEmpty) await _executeBrainPlan(proposal);
    }
    await _resumeWakeIfEnabled();
    return true;
  }

  /// Resolves the pending confirmation exactly once. The claim
  /// (clearing the request + pending plan/match) happens
  /// synchronously, before any await, so a verbal "yes"
  /// arriving while a tap-No is mid-resolution — or the timer
  /// firing during either — finds nothing pending and does
  /// nothing. Returns false when there was nothing to resolve.
  /// Tap safer/original button. Same single claim as verbal.
  Future<void> chooseSaferByTap(bool safer) =>
      _resolveConfirmation(true, useSaferRoute: safer);

  Future<bool> _resolveConfirmation(
    bool yes, {
    bool timedOut = false,
    bool useSaferRoute = false,
  }) async {
    if (_confirmationRequest == null) return false;
    final confirmationKind = _confirmationRequest!.kind;
    _confirmationRequest = null;
    _confirmationTimer?.cancel();
    _confirmationTimer = null;
    final plan = _pendingBrainPlan;
    final heardCommand = _pendingHeardCommand;
    final heardOriginal = _pendingHeardOriginal;
    final heardConfidence = _pendingHeardConfidence;
    _pendingHeardCommand = null;
    _pendingHeardOriginal = null;
    _pendingHeardConfidence = null;
    _pendingBrainPlan = null;
    // Hearing learning + calibration, from the driver's own
    // answer only. Yes teaches the lexicon (original hearing
    // -> words read back; identity when no lexicon rewrite
    // was involved). An explicit no to a repeat-back arms a
    // correction: the next known command is what was meant.
    // Timeout teaches nothing — silence is not a correction.
    _logHearing(
      kind: heardCommand != null
          ? parseVoiceCommand(heardCommand).kind.name
          : confirmationKind.name,
      confidence: heardConfidence,
      outcome: yes
          ? VoiceHearingOutcome.confirmed
          : timedOut
          ? VoiceHearingOutcome.timedOut
          : VoiceHearingOutcome.rejected,
    );
    if (heardCommand != null) {
      if (yes) {
        final correction = _correctionCandidate;
        if (correction != null &&
            PersonalVoiceLexicon.keyFor(correction.rejected) !=
                PersonalVoiceLexicon.keyFor(heardCommand)) {
          hearing.lexicon.learn(correction.rejected, heardCommand, at: _now());
          _correctionCandidate = null;
        } else {
          hearing.lexicon.learn(
            heardOriginal ?? heardCommand,
            heardCommand,
            at: _now(),
          );
        }
        unawaited(hearing.save());
      } else if (!timedOut) {
        if (heardOriginal != null &&
            PersonalVoiceLexicon.keyFor(heardOriginal) !=
                PersonalVoiceLexicon.keyFor(heardCommand)) {
          // The lexicon produced words the driver rejected:
          // un-teach that mapping.
          hearing.lexicon.recordRejection(heardOriginal, at: _now());
          unawaited(hearing.save());
        }
        _correctionCandidate = (
          rejected: heardOriginal ?? heardCommand,
          at: _now(),
        );
      }
    }
    final match = _pendingMatch;
    _pendingMatch = null;
    final choices = _pendingRouteChoices;
    _pendingRouteChoices = null;
    final choiceWasWatch =
        _pendingRouteChoiceAction?['action'] == 'watch_route';
    _pendingRouteChoiceAction = null;
    _pendingSaferChoice = false;
    _unsureYesCount = 0;
    // A tap can land during the readback: cut the speech so the
    // result summary is not talked over. Verbal answers arrive
    // while listening, when nothing is speaking.
    _speechGeneration++;
    if (!_disposed) notifyListeners();
    await _engine.stopCommand();
    if (_phase == VoicePhase.speaking) await _tts.stop();
    if (yes) {
      if (heardCommand != null) {
        await _handleTranscript(heardCommand, confirmedHeard: true);
      } else if (plan != null) {
        await _executeBrainPlan(plan, useSaferRoute: useSaferRoute);
      } else if (match != null) {
        await _answerRisk(match);
      } else {
        await _speak(kVoiceUnknownText);
      }
    } else if (timedOut) {
      await _speak(
        choices != null
            ? 'I did not hear a route, so I cancelled. '
                  '${choiceWasWatch ? 'Nothing is being watched. Ask me to watch your route any time.' : 'Ask how your route is any time.'}'
            : heardCommand != null
            ? 'I did not hear yes, so I did nothing. Say the command again when ready.'
            : 'I did not hear yes, so I cancelled. Nothing was done.',
      );
    } else {
      await _speak(
        choices != null
            ? 'Okay, cancelled. '
                  '${choiceWasWatch ? 'Nothing is being watched.' : 'Ask how your route is any time.'}'
            : heardCommand != null
            ? 'Okay, I will not do that. Say the command again.'
            : plan != null
            ? 'Okay, cancelled. Nothing was done.'
            : 'Okay, cancelled. Say the intersection again, '
                  'like risk at State and 79th.',
      );
    }
    await _resumeWakeIfEnabled();
    return true;
  }

  /// Drops a pending confirmation without executing and
  /// without speaking (stop / barge-in: the driver cut in, so
  /// silence is the acknowledgement). Same single claim as
  /// [_resolveConfirmation], minus the spoken outcome.
  void _cancelConfirmationSilently() {
    if (_confirmationRequest == null &&
        _pendingBrainPlan == null &&
        _pendingMatch == null &&
        _pendingRouteChoices == null) {
      return;
    }
    _confirmationRequest = null;
    _confirmationTimer?.cancel();
    _confirmationTimer = null;
    _pendingBrainPlan = null;
    _pendingMatch = null;
    _pendingRouteChoices = null;
    _pendingRouteChoiceAction = null;
    _pendingSaferChoice = false;
    _pendingHeardCommand = null;
    _pendingHeardOriginal = null;
    _pendingHeardConfidence = null;
    _unsureYesCount = 0;
    _speechGeneration++;
    if (!_disposed) notifyListeners();
  }

  /// Tap-to-talk. While speaking, a tap is barge-in: cut the speech.
  /// While listening, a tap cancels. Otherwise start listening.
  Future<void> tapToTalk() async {
    if (!enabled) {
      await _speak(
        'Voice commands are an Exclusive feature. '
        'Spoken alerts and voice control unlock with Exclusive.',
      );
      return;
    }
    switch (_phase) {
      case VoicePhase.speaking:
        // Barge-in: cut the speech. A confirmation whose
        // readback was cut is cancelled too (popup and all) —
        // the driver never heard it, so a later "yes" must not
        // execute it.
        _cancelConfirmationSilently();
        await _tts.stop();
        _setPhase(VoicePhase.idle);
        return;
      case VoicePhase.listening:
      case VoicePhase.confirming:
        // Tap while the popup is up is a cancel, same as stop.
        _cancelConfirmationSilently();
        await _engine.stopCommand();
        _setPhase(VoicePhase.idle);
        await _resumeWakeIfEnabled();
        return;
      case VoicePhase.thinking:
        // Barge-in while the brain thinks: cancel the request.
        // The late answer is dropped by generation check.
        _brainGeneration++;
        _setPhase(VoicePhase.idle);
        await _speak('Cancelled.');
        await _resumeWakeIfEnabled();
        return;
      case VoicePhase.idle:
        await _listen();
    }
  }

  Future<void> _listen({bool confirming = false}) async {
    // A tap/timeout/stop may resolve the confirmation while the
    // awaits below are in flight; never start (or keep) a
    // yes/no session for a decision that is already made.
    bool confirmationGone() => confirming && _confirmationRequest == null;
    if (!await _engine.isAvailable()) {
      if (confirmationGone()) return;
      await _speak(
        confirming
            ? 'Voice recognition is not available on this phone. '
                  'Tap your choice on screen.'
            : 'Voice recognition is not available on this phone. '
                  'Everything still works by touch.',
      );
      _keepConfirmationAwaitingTap(confirming);
      return;
    }
    if (!await _engine.requestPermission()) {
      if (confirmationGone()) return;
      await _speak(
        confirming
            ? 'Microphone permission is off, so I cannot hear your '
                  'answer. Tap your choice on screen.'
            : 'Redunator needs microphone permission for voice '
                  'commands. You can allow it in Settings. Nothing '
                  'is recorded or sent anywhere.',
      );
      _keepConfirmationAwaitingTap(confirming);
      return;
    }
    if (confirmationGone()) return;
    // The wake loop and a command session share one recognizer;
    // wake pauses while a command runs, resumes after.
    if (_wakeEnabled) await _engine.stopWake();
    if (confirmationGone()) return;
    // Screen-context biasing for this session: pending
    // decision answers first, then routes/lexicon/base.
    await _pushBiasingPhrases();
    if (confirmationGone()) return;
    _setPhase(confirming ? VoicePhase.confirming : VoicePhase.listening);
    final started = await _engine.startCommand();
    if (confirmationGone()) {
      if (started) await _engine.stopCommand();
      return;
    }
    if (!started) {
      if (confirming) {
        await _speak('I could not start listening. Tap your choice on screen.');
        _keepConfirmationAwaitingTap(confirming);
        return;
      }
      _setPhase(VoicePhase.idle);
      await _speak('I could not start listening. Try again.');
      await _resumeWakeIfEnabled();
      return;
    }
    // Listening for yes/no: the answer window starts now.
    if (confirming) _armConfirmationTimer();
  }

  /// Verbal answering is unavailable (no recognizer, no mic
  /// permission, session failed to start) but the popup is up:
  /// stay in confirming, arm the timeout, and let tap Yes/No
  /// or expiry resolve it. Wake stays paused meanwhile.
  void _keepConfirmationAwaitingTap(bool confirming) {
    if (!confirming || _confirmationRequest == null) return;
    _setPhase(VoicePhase.confirming);
    _armConfirmationTimer();
  }

  /// Wake-word opt-in toggle (Settings). Default OFF. Turning it on
  /// asks for mic permission first; the foreground service and its
  /// persistent notification start immediately so the cost is
  /// visible, never hidden.
  Future<bool> setWakeEnabled(bool on) async {
    if (on == _wakeEnabled) return true;
    if (!on) {
      _wakeEnabled = false;
      await _engine.stopWake();
      notifyListeners();
      return true;
    }
    if (!enabled) return false;
    if (!await _engine.isAvailable()) return false;
    if (!await _engine.requestPermission()) return false;
    await _pushBiasingPhrases();
    final started = await _engine.startWake();
    _wakeEnabled = started;
    notifyListeners();
    return started;
  }

  Future<void> _resumeWakeIfEnabled() async {
    if (_wakeEnabled && _phase == VoicePhase.idle) {
      await _engine.startWake();
    }
  }

  void _onEvent(VoiceInputEvent event) {
    switch (event) {
      case VoicePartial(:final text):
        _lastHeard = text;
        notifyListeners();
      case VoiceFinal():
        unawaited(_handleFinal(event));
      case VoiceWake(:final trailingCommand, :final confidence):
        unawaited(_handleWake(trailingCommand, confidence: confidence));
      case VoiceInputError(:final code, :final message):
        unawaited(_handleError(code, message));
      case VoiceBarge(
        :final word,
        :final category,
        :final isExact,
        :final elapsedMs,
      ):
        unawaited(_handleBarge(word, category, isExact, elapsedMs));
      case VoiceListeningChanged():
        break;
    }
  }

  Future<void> _handleBarge(
    String word,
    String? category,
    bool isExact,
    int? elapsedMs,
  ) async {
    // Freda's own prompt contains "say yes": demand exact match
    // and not-instant timing before a partial can decide.
    if (!isExact || (elapsedMs != null && elapsedMs < 800)) return;
    if (category == 'stop' || word == 'stop' || word == 'cancel') {
      _speechGeneration++;
      await _tts.stop();
      _cancelConfirmationSilently();
      _setPhase(VoicePhase.idle);
      return;
    }
    if (_confirmationRequest == null) return;
    if (category == 'yes') {
      await _engine.stopCommand();
      await _resolveConfirmation(true);
    } else if (category == 'no') {
      await _engine.stopCommand();
      await _resolveConfirmation(false);
    }
  }

  Future<void> _handleWake(String trailingCommand, {double? confidence}) async {
    if (!enabled || !_wakeEnabled) return;
    if (_confirmationRequest != null && _phase != VoicePhase.speaking) {
      // Popup is up: "hey Freda, yes/no" answers it; a bare
      // wake word just re-opens the yes/no session. Anything
      // else re-prompts (see execute) instead of clobbering
      // the pending decision.
      if (trailingCommand.trim().isEmpty) {
        await _listen(confirming: true);
      } else {
        await _handleTranscript(trailingCommand);
      }
      return;
    }
    if (_phase == VoicePhase.speaking) {
      // Barge-in by wake word: cut speech, then listen. A
      // confirmation whose readback was cut is cancelled
      // with it.
      _cancelConfirmationSilently();
      await _tts.stop();
      _setPhase(VoicePhase.idle);
    }
    if (trailingCommand.trim().isEmpty) {
      await _speak('Yes?');
      await _listen();
      return;
    }
    // Personal lexicon before parse, same as tap-to-talk;
    // repeat-back bar from the current noise profile (the
    // wake session reports no ambient level of its own, so
    // recent command sessions set the profile).
    final hit = hearing.lexicon.apply(trailingCommand, at: _now());
    final effective = hit?.intended ?? trailingCommand;
    final kind = parseVoiceCommand(effective).kind;
    if (confidence != null &&
        !(hit?.trusted ?? false) &&
        confidence < hearingThresholds.repeatBackBelow &&
        kind != VoiceCommandKind.stop &&
        kind != VoiceCommandKind.unknown &&
        !_isReadOnlyAsk(effective, kind)) {
      await _askHeardCommand(
        effective,
        original: trailingCommand,
        confidence: confidence,
      );
    } else {
      await _handleTranscript(effective, confidence: confidence);
    }
  }

  Future<void> _handleError(String code, String message) async {
    if (_confirmationRequest != null) {
      // Recognizer died while confirming (no-match, speech
      // timeout, car noise): the verbal path is gone but the
      // popup stays up for tap Yes/No until the answer window
      // expires, and expiry is a No. Nothing executes, wake
      // stays paused, and the countdown is not extended.
      if (_phase == VoicePhase.confirming) {
        final readback = _lastSpoken;
        await _speak(
          'I could not hear you. Tap your choice on screen. '
          'If you do nothing, I will cancel.',
        );
        _lastSpoken = readback; // "repeat" still means the plan
        if (_confirmationRequest != null) {
          _setPhase(VoicePhase.confirming);
          _armConfirmationTimer();
        }
      }
      return;
    }
    if (_phase == VoicePhase.idle) return; // wake-loop noise
    _setPhase(VoicePhase.idle);
    final spoken = switch (code) {
      'no_match' || 'speech_timeout' =>
        'I did not hear a command. Tap the microphone and try again.',
      'permission' =>
        'Microphone permission is off. You can allow it in Settings.',
      'unavailable' => 'Voice recognition is not available on this phone.',
      _ => 'Voice input hit a problem. $message',
    };
    await _speak(spoken);
    await _resumeWakeIfEnabled();
  }

  /// True when acting on [transcript] only reads or informs:
  /// deterministic queries (nearest / risk / safest / digest /
  /// help / repeat) and direct read-only brain asks
  /// (conditions, route check, camera status). These skip
  /// low-confidence repeat-back — a mishear costs a wrong
  /// spoken answer the driver re-asks, while repeat-back on
  /// every noisy "what are conditions" created a yes/no loop
  /// Freda herself could not hear through (Gabriel,
  /// 2027-01-01). State-changing asks keep every guard.
  bool _isReadOnlyAsk(String transcript, VoiceCommandKind kind) {
    switch (kind) {
      case VoiceCommandKind.nearestCamera:
      case VoiceCommandKind.riskAt:
      case VoiceCommandKind.safestLeave:
      case VoiceCommandKind.readDigest:
      case VoiceCommandKind.help:
      case VoiceCommandKind.repeat:
        return true;
      case VoiceCommandKind.brainRequest:
        return brain?.isReadOnlyDirectCommand(transcript) ??
            isReadOnlyDirectCommandText(transcript);
      default:
        return false;
    }
  }

  /// Final recognizer result: rank alternatives (personal
  /// lexicon applied before judging each one), then act —
  /// or, for a state-changing command heard below the
  /// current noise profile's repeat-back bar, repeat back
  /// and ask yes/no. A mapping the driver has confirmed
  /// twice is trusted and skips repeat-back. Read-only asks
  /// act directly. A "yes" answer uses its own lower,
  /// profile-adjusted bar: single-word confidence runs low,
  /// two alternatives agreeing on yes accept at once, and a
  /// second consecutive low-confidence yes accepts — the
  /// loop escape. Tap Yes/No is always up meanwhile. Every
  /// decision lands in the privacy-safe calibration log
  /// (kind/bucket/ambient/outcome only).
  Future<void> _handleFinal(VoiceFinal event) async {
    final confirming =
        _confirmationRequest != null || _phase == VoicePhase.confirming;
    hearing.noise.addSample(event.ambientRmsDb, at: _now());
    final thresholds = hearingThresholds;
    final candidates = event.alternatives.isNotEmpty
        ? event.alternatives
        : [VoiceTranscriptCandidate(event.text, confidence: event.confidence)];
    final chosen = chooseVoiceTranscript(
      candidates,
      awaitingConfirmation: confirming,
      isDirect: (t) => brain?.hasDirectCommand(t) ?? false,
      // Lexicon before parse: a learned mishear ranks as the
      // command the driver meant. Peek only — ranking an
      // alternative must not keep a stale mapping alive.
      transform: (t) =>
          hearing.lexicon.apply(t, at: _now(), touch: false)?.intended ?? t,
    );
    final original = chosen.text.isEmpty ? event.text : chosen.text;
    final hit = confirming ? null : hearing.lexicon.apply(original, at: _now());
    final transcript = hit?.intended ?? original;
    final confidence = chosen.confidence ?? event.confidence;
    final kind = parseVoiceCommand(
      transcript,
      awaitingConfirmation: confirming,
    ).kind;
    if (confirming && kind == VoiceCommandKind.confirmYes) {
      // Alternatives agreeing on yes is independent evidence
      // the recognizer's own confidence number understates.
      final yesVotes = candidates
          .where(
            (c) =>
                parseVoiceCommand(c.text, awaitingConfirmation: true).kind ==
                VoiceCommandKind.confirmYes,
          )
          .length;
      final unsureYes =
          confidence != null &&
          confidence < thresholds.yesBelow &&
          yesVotes < 2;
      if (unsureYes && _unsureYesCount == 0) {
        _unsureYesCount++;
        _logHearing(
          kind: kind.name,
          confidence: confidence,
          outcome: VoiceHearingOutcome.yesReprompt,
          engine: event.engine,
        );
        final readback = _lastSpoken;
        await _speak(
          'I am not sure I heard yes. Say yes again, '
          'or tap Yes on screen.',
        );
        _lastSpoken = readback;
        if (_confirmationRequest != null) {
          await _listen(confirming: true);
        }
        return;
      }
      // Sure yes, agreeing alternatives, or the second yes in
      // a row: accept. (A low-confidence "no" below still
      // cancels — that is the safe direction.)
      await _handleTranscript(transcript);
      return;
    }
    final unsure =
        confidence != null &&
        !(hit?.trusted ?? false) &&
        confidence < thresholds.repeatBackBelow;
    if (unsure && kind != VoiceCommandKind.stop) {
      if (confirming) {
        if (kind == VoiceCommandKind.confirmNo) {
          await _handleTranscript(transcript);
          return;
        }
      } else if (transcript.trim().isNotEmpty &&
          kind != VoiceCommandKind.unknown &&
          !_isReadOnlyAsk(transcript, kind)) {
        _logHearing(
          kind: kind.name,
          confidence: confidence,
          outcome: VoiceHearingOutcome.repeatBackAsked,
          engine: event.engine,
        );
        await _askHeardCommand(
          transcript,
          original: original,
          confidence: confidence,
        );
        return;
      }
    }
    await _handleTranscript(transcript, confidence: confidence);
  }

  Future<void> _askHeardCommand(
    String transcript, {
    String? original,
    double? confidence,
  }) async {
    final heard = normalizeVoiceText(transcript);
    final question =
        'It is noisy, so I want to be sure. I heard: $heard. '
        'Is that right? Say yes or no.';
    _beginConfirmation(
      VoiceConfirmationRequest(
        kind: VoiceConfirmationKind.heardCommand,
        title: 'Did I hear that right?',
        body: '$question\n\nOr tap a button below. No answer does nothing.',
        yesLabel: 'Yes, that is right',
        noLabel: 'No, say it again',
        timeout: confirmationTimeout,
      ),
      heardCommand: transcript,
      heardOriginal: original ?? transcript,
      heardConfidence: confidence,
    );
    await _speak(question);
    if (_confirmationRequest != null && _pendingHeardCommand == transcript) {
      await _listen(confirming: true);
    }
  }

  Future<void> _handleTranscript(
    String transcript, {
    bool confirmedHeard = false,
    double? confidence,
  }) async {
    _lastHeard = transcript;
    // A confirmed repeat-back is a fresh command, not an answer
    // to the popup that just resolved: parse it standalone even
    // though the phase still reads confirming.
    final confirming =
        !confirmedHeard &&
        (_confirmationRequest != null || _phase == VoicePhase.confirming);
    final command = parseVoiceCommand(
      transcript,
      awaitingConfirmation: confirming,
    );
    // Echo guard (fuzzy token overlap vs the last spoken
    // sentence, inside a short window after speaking): never
    // obey our own reply picked up by the mic. A repeat-back
    // command the driver just confirmed always bypasses —
    // the question itself contains the command ("I heard:
    // watch my route at 7 weekdays"), so without the bypass
    // the guard silently swallowed every confirmed command
    // over two words and Freda never continued the task
    // (apk96). Outside a confirmation, a clean deterministic
    // command is the driver talking, not an echo, even when
    // Freda just said those words ("read my digest" after
    // help); garble and brain-request fragments of her own
    // sentences are what get ignored. While confirming, any
    // echo-shaped hearing is ignored and the popup stays.
    const deterministic = {
      VoiceCommandKind.nearestCamera,
      VoiceCommandKind.riskAt,
      VoiceCommandKind.safestLeave,
      VoiceCommandKind.readDigest,
      VoiceCommandKind.reportTicket,
      VoiceCommandKind.repeat,
      VoiceCommandKind.help,
      VoiceCommandKind.undoThat,
      VoiceCommandKind.stop,
    };
    if (!confirmedHeard &&
        (confirming || !deterministic.contains(command.kind)) &&
        _echoGuard.isEcho(
          heardText: transcript,
          lastSpoken: _lastSpoken,
          spokenAt: _lastSpokenAt,
          now: _now(),
        )) {
      _logHearing(
        kind: command.kind.name,
        confidence: null,
        outcome: VoiceHearingOutcome.echoIgnored,
      );
      if (_confirmationRequest == null) {
        _setPhase(VoicePhase.idle);
        await _resumeWakeIfEnabled();
      }
      return;
    }
    if (!confirming && !confirmedHeard) {
      _logHearing(
        kind: command.kind.name,
        confidence: confidence,
        outcome: command.kind == VoiceCommandKind.unknown
            ? VoiceHearingOutcome.unknown
            : VoiceHearingOutcome.acted,
      );
    }
    // Correction learning: the driver rejected a repeat-back
    // with an explicit no and is now saying the command
    // again. A fresh known command within a minute is the
    // correction — teach rejected hearing -> these words.
    // The candidate is spent either way, so an unrelated
    // command minutes later teaches nothing.
    final correction = _correctionCandidate;
    if (correction != null && !confirming && !confirmedHeard) {
      _correctionCandidate = null;
      if (_now().difference(correction.at) <= const Duration(minutes: 1) &&
          command.kind != VoiceCommandKind.unknown &&
          command.kind != VoiceCommandKind.confirmYes &&
          command.kind != VoiceCommandKind.confirmNo &&
          command.kind != VoiceCommandKind.stop &&
          PersonalVoiceLexicon.keyFor(correction.rejected) !=
              PersonalVoiceLexicon.keyFor(transcript)) {
        if (hearing.lexicon.learn(
          correction.rejected,
          transcript,
          at: _now(),
        )) {
          unawaited(hearing.save());
        }
      }
    }
    await execute(command);
  }

  /// Executes one parsed command. Public for tests.
  Future<void> execute(VoiceCommand command) async {
    // While the popup is up, only yes/no/stop (and repeat of
    // the readback) may act. Anything else — a new brain
    // request, a deterministic command — would clobber or
    // bypass the pending decision, so re-prompt and keep
    // listening; tap and timeout still resolve it.
    if (_confirmationRequest != null &&
        _pendingRouteChoices != null &&
        command.kind != VoiceCommandKind.stop &&
        command.kind != VoiceCommandKind.repeat) {
      // Route-choice popup: answer by number or name; no /
      // cancel / stop cancels; anything else re-prompts the
      // list. A bare yes picks nothing — which route?
      if (command.kind == VoiceCommandKind.confirmNo) {
        await _resolveConfirmation(false);
        return;
      }
      final pick = matchRouteChoiceAnswer(
        command.rawText,
        _pendingRouteChoices!,
      );
      if (pick != null) {
        await _resolveRouteChoice(pick);
        return;
      }
      final readback = _lastSpoken;
      await _speak(
        'Say the number or the route name, or tap it on screen. '
        '$readback',
      );
      _lastSpoken = readback;
      if (_confirmationRequest != null) {
        await _listen(confirming: true);
      }
      return;
    }
    if (_confirmationRequest != null && _pendingSaferChoice) {
      final heard = command.rawText.toLowerCase();
      if (command.kind == VoiceCommandKind.confirmNo ||
          RegExp(r'\b(cancel|never mind)\b').hasMatch(heard)) {
        await _resolveConfirmation(false);
        return;
      }
      if (command.kind != VoiceCommandKind.stop &&
          command.kind != VoiceCommandKind.repeat) {
        if (RegExp(r'\bsafer\b|\bsafe route\b|\bsafe root\b').hasMatch(heard)) {
          await _resolveConfirmation(true, useSaferRoute: true);
          return;
        }
        if (RegExp(r'\b(original|fastest|keep|this one)\b').hasMatch(heard)) {
          await _resolveConfirmation(true, useSaferRoute: false);
          return;
        }
        final readback = _lastSpoken;
        await _speak(
          'Say safer for the safer route, original to keep the '
          'first route, or no to cancel. Or tap your choice.',
        );
        _lastSpoken = readback;
        if (_confirmationRequest != null) {
          await _listen(confirming: true);
        }
        return;
      }
    }
    if (_confirmationRequest != null &&
        command.kind != VoiceCommandKind.confirmYes &&
        command.kind != VoiceCommandKind.confirmNo &&
        command.kind != VoiceCommandKind.stop &&
        command.kind != VoiceCommandKind.repeat) {
      final readback = _lastSpoken;
      await _speak('Please say yes or no, or tap Yes or No on screen.');
      _lastSpoken = readback;
      if (_confirmationRequest != null) {
        await _listen(confirming: true);
      }
      return;
    }
    switch (command.kind) {
      case VoiceCommandKind.stop:
        // Stop cancels a pending confirmation too (popup,
        // timer, plan) — it must never execute afterwards.
        _cancelConfirmationSilently();
        await _tts.stop();
        await _engine.stopCommand();
        _brainGeneration++;
        _setPhase(VoicePhase.idle);
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.repeat:
        if (_lastSpoken.isEmpty) {
          await _speak('Nothing to repeat yet.');
        } else {
          await _speak(_lastSpoken);
        }
        if (_confirmationRequest != null) {
          // Repeated the readback; back to waiting for yes/no.
          await _listen(confirming: true);
        } else {
          await _resumeWakeIfEnabled();
        }
      case VoiceCommandKind.help:
        await _speak(kVoiceHelpText);
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.confirmYes:
        // Same single claim as tap Yes: if a tap/timeout/stop
        // already resolved it, this late "yes" is a no-op —
        // it must not execute (or re-propose) anything.
        if (!await _resolveConfirmation(true)) {
          await _speak(kVoiceUnknownText);
          await _resumeWakeIfEnabled();
        }
      case VoiceCommandKind.confirmNo:
        if (!await _resolveConfirmation(false)) {
          await _speak(
            'Okay, cancelled. Say the intersection again, '
            'like risk at State and 79th.',
          );
          await _resumeWakeIfEnabled();
        }
      case VoiceCommandKind.undoThat:
        // Deterministic and offline: the action log is local,
        // so undo works even when the brain is not configured.
        final brainService = brain;
        if (brainService == null) {
          await _speak('Nothing to undo.');
        } else {
          _setPhase(VoicePhase.thinking);
          await _speak(await brainService.undoLast());
        }
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.brainRequest:
        await _handleBrainRequest(
          command.brainRequest ?? command.rawText,
          explicit: true,
        );
      case VoiceCommandKind.nearestCamera:
        await _answerNearest();
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.riskAt:
        await _answerRiskQuery(command.cameraQuery ?? '');
      // Confirmation flow keeps wake paused until yes/no resolves;
      // _answerRiskQuery resumes it when no question is pending.
      case VoiceCommandKind.safestLeave:
        await _answerSafestLeave();
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.readDigest:
        await _answerDigest();
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.reportTicket:
        final open = onReportTicket;
        if (open != null) {
          await _speak(
            'Opening the ticket report. Pick the camera and time '
            'when you are stopped.',
          );
          open();
        } else {
          await _speak(
            'Ticket reporting is on the main screen, top right. '
            'Use it when you are stopped.',
          );
        }
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.unknown:
        // A bare yes/no with nothing pending is a stray answer
        // (e.g. the verbal "yes" that lost the race to a tap,
        // or arrived after the timeout). It must not fall
        // through to the brain and re-propose the very plan
        // that was just declined/expired.
        final stray = parseVoiceCommand(
          command.rawText,
          awaitingConfirmation: true,
        );
        if (stray.kind == VoiceCommandKind.confirmYes ||
            stray.kind == VoiceCommandKind.confirmNo) {
          _setPhase(VoicePhase.idle);
          await _resumeWakeIfEnabled();
          return;
        }
        // Fallback: speech the deterministic parser cannot
        // handle goes to the brain when one is configured, with
        // a spoken handoff. Without a brain, the plain guidance
        // it has always given — behavior unchanged.
        final brainService = brain;
        if (brainService != null &&
            brainService.enabled &&
            command.rawText.trim().isNotEmpty &&
            (brainService.hasDirectCommand(command.rawText) ||
                await brainService.isConfigured())) {
          await _handleBrainRequest(command.rawText, explicit: false);
        } else {
          await _speak(kVoiceUnknownText);
          await _resumeWakeIfEnabled();
        }
    }
  }

  /// Brain request flow: spoken handoff, propose + validate,
  /// readback, then either immediate read-only answers or a
  /// spoken yes/no for consequential plans. Timeouts and
  /// unconfigured brains fail plainly, never silently.
  Future<void> _handleBrainRequest(
    String request, {
    required bool explicit,
  }) async {
    final brainService = brain;
    if (brainService == null || !brainService.enabled) {
      await _speak(explicit ? kBrainUnconfiguredText : kVoiceUnknownText);
      await _resumeWakeIfEnabled();
      return;
    }
    final direct = brainService.hasDirectCommand(request);
    if (!direct && !await brainService.isConfigured()) {
      await _speak(explicit ? kBrainUnconfiguredText : kVoiceUnknownText);
      await _resumeWakeIfEnabled();
      return;
    }
    final generation = ++_brainGeneration;
    // Clear route/settings commands parse instantly; no
    // thinking handoff (and no model wait) for them.
    if (!direct) await _speak('Let me think about that.');
    if (generation != _brainGeneration) return; // barged in
    _setPhase(VoicePhase.thinking);
    BrainProposal proposal;
    try {
      proposal = await brainService.propose(request);
    } on BrainException catch (e) {
      if (generation != _brainGeneration) return;
      await _speak(e.spoken);
      await _resumeWakeIfEnabled();
      return;
    } catch (_) {
      if (generation != _brainGeneration) return;
      await _speak(kBrainTimeoutText);
      await _resumeWakeIfEnabled();
      return;
    }
    if (generation != _brainGeneration) return; // cancelled
    if (proposal.routeChoices.isNotEmpty) {
      // Several saved routes and the ask did not pick one:
      // speak the numbered list, show tap buttons, listen
      // for a number or name. Timeout cancels; no guess.
      final prompt = proposal.routeChoicePrompt();
      _beginConfirmation(
        VoiceConfirmationRequest(
          kind: VoiceConfirmationKind.routeChoice,
          title: 'Which route?',
          body:
              '$prompt\n\nNo answer cancels — '
              '${proposal.routeChoiceAction?['action'] == 'watch_route' ? 'nothing is watched.' : 'nothing is checked.'}',
          yesLabel: '',
          noLabel: 'Cancel',
          timeout: confirmationTimeout,
          options: proposal.routeChoices,
        ),
        routeChoices: proposal.routeChoices,
        routeChoiceAction: proposal.routeChoiceAction,
      );
      await _speak(prompt);
      if (_confirmationRequest != null && _pendingRouteChoices != null) {
        await _listen(confirming: true);
      }
      return;
    }
    if (proposal.isEmpty || !proposal.needsConfirmation) {
      // Read-only (or nothing usable): readback carries any
      // dropped-step report; answers follow immediately.
      final readback = proposal.readback();
      if (readback.isNotEmpty) await _speak(readback);
      if (!proposal.isEmpty) await _executeBrainPlan(proposal);
      await _resumeWakeIfEnabled();
      return;
    }
    // Consequential: show the tap Yes/No popup with the
    // readback, speak the readback, then listen for verbal
    // yes/no. Either path resolves it; nothing executes on
    // refusal, timeout, or barge-in. The popup goes up before
    // the readback so a tap can answer (or cancel) mid-speech.
    final readback = proposal.readback();
    final safer = proposal.hasSaferChoice;
    _beginConfirmation(
      VoiceConfirmationRequest(
        kind: VoiceConfirmationKind.brainPlan,
        title: safer ? 'Safer route found' : 'Confirm: do this plan?',
        body: safer
            ? '$readback\n\nSay safer or original, or tap a button '
                  'below. No answer cancels — nothing is saved or changed.'
            : '$readback\n\nSay yes or no, or tap a button below. '
                  'No answer cancels — nothing is done.',
        yesLabel: 'Yes, do it',
        noLabel: 'No, cancel',
        timeout: confirmationTimeout,
        options: safer
            ? const ['Save safer route', 'Save original route']
            : const [],
      ),
      plan: proposal,
      saferChoice: safer,
    );
    await _speak(readback);
    if (_confirmationRequest != null && _pendingBrainPlan == proposal) {
      await _listen(confirming: true);
    }
  }

  Future<void> _executeBrainPlan(
    BrainProposal proposal, {
    bool useSaferRoute = false,
  }) async {
    final brainService = brain;
    if (brainService == null) return;
    _setPhase(VoicePhase.thinking);
    final lines = await brainService.execute(
      proposal,
      useSaferRoute: useSaferRoute,
    );
    // One spoken summary, short enough for driving. Individual
    // results are in the action log.
    await _speak(lines.join(' '));
  }

  Future<void> _speak(String text) async {
    _lastSpoken = text;
    _lastSpokenAt = _now();
    final generation = ++_speechGeneration;
    _setPhase(VoicePhase.speaking);
    final engine = _engine;
    if (engine is VoiceSpeakingSink) {
      await (engine as VoiceSpeakingSink).setSpeaking(true);
    }
    try {
      await _tts.speak(text);
    } finally {
      if (engine is VoiceSpeakingSink) {
        await (engine as VoiceSpeakingSink).setSpeaking(false);
      }
    }
    // If this utterance was cut (barge-in, tap during the
    // readback), its completion must not idle whatever
    // replaced it (e.g. the execution summary).
    if (generation == _speechGeneration && _phase == VoicePhase.speaking) {
      _setPhase(VoicePhase.idle);
    }
  }

  Future<void> _answerNearest() async {
    _setPhase(VoicePhase.thinking);
    try {
      final pos = await _data.position();
      if (pos == null) {
        await _speak(
          'I need your location for the nearest camera. '
          'Check location permission.',
        );
        return;
      }
      final cams = await _data.cameras();
      Intersection? best;
      var bestM = double.infinity;
      for (final c in cams) {
        if (c.latitude == null || c.longitude == null) continue;
        final d = _haversineM(
          pos.latitude,
          pos.longitude,
          c.latitude!,
          c.longitude!,
        );
        if (d < bestM) {
          bestM = d;
          best = c;
        }
      }
      if (best == null) {
        await _speak('I could not load the camera list. Try again.');
        return;
      }
      final band = _bandForToday(best);
      final dist = bestM >= 1000
          ? '${(bestM / 1000).toStringAsFixed(1)} kilometres'
          : '${bestM.round()} metres';
      final kind = best.isSpeed ? 'speed camera' : 'red light camera';
      await _speak(
        'Nearest $kind: ${best.intersection}, $dist away. '
        'Risk today: $band.',
      );
    } catch (_) {
      await _speak('I could not check cameras right now. Try again.');
    }
  }

  String _bandForToday(Intersection c) {
    final weekend = DateTime.now().weekday >= 6;
    return (weekend ? c.typicalWeekendBand : c.typicalWeekdayBand)
        .toLowerCase();
  }

  Future<void> _answerRiskQuery(String query) async {
    _setPhase(VoicePhase.thinking);
    try {
      final cams = await _data.cameras();
      final matches = matchCameras(
        query,
        cams.map((c) => (cameraId: c.cameraId, intersection: c.intersection)),
      );
      if (matches.isEmpty) {
        await _speak(
          'I could not find a camera at $query. '
          'Say it like: risk at State and 79th.',
        );
        await _resumeWakeIfEnabled();
        return;
      }
      final top = matches.first;
      final margin = matches.length > 1 ? top.score - matches[1].score : 1.0;
      if (top.score >= kCameraMatchConfident && margin >= kCameraMatchMargin) {
        await _answerRisk(top);
        await _resumeWakeIfEnabled();
        return;
      }
      // Close call: ask, never guess silently. Same popup +
      // verbal yes/no + timeout-as-no as brain confirmations.
      final question = 'Did you mean ${top.intersection}? Say yes or no.';
      _beginConfirmation(
        VoiceConfirmationRequest(
          kind: VoiceConfirmationKind.ambiguousCamera,
          title: 'Did you mean this camera?',
          body:
              '$question\n\nOr tap a button below. '
              'No answer cancels.',
          yesLabel: 'Yes, that camera',
          noLabel: 'No, not that one',
          timeout: confirmationTimeout,
        ),
        match: top,
      );
      await _speak(question);
      if (_confirmationRequest != null && _pendingMatch == top) {
        await _listen(confirming: true);
      }
    } catch (_) {
      await _speak('I could not check that camera right now.');
      await _resumeWakeIfEnabled();
    }
  }

  Future<void> _answerRisk(CameraMatch match) async {
    _setPhase(VoicePhase.thinking);
    try {
      final cams = await _data.cameras();
      final cam = cams.where((c) => c.cameraId == match.cameraId);
      if (cam.isNotEmpty && cam.first.isSpeed) {
        final c = cam.first;
        await _speak(
          '${c.intersection} is a speed camera. '
          'Typical risk: ${_bandForToday(c)}, about '
          '${(DateTime.now().weekday >= 6 ? c.typicalWeekendPred : c.typicalWeekdayPred).round()} '
          'tickets a day, based on history.',
        );
        return;
      }
      final p = await _data.predict(match.cameraId);
      final hour = DateTime.now().hour;
      final entry = p.hourEntry(hour);
      final hourly = entry == null
          ? ''
          : ' This hour, estimate ${entry.band.toLowerCase()}.';
      await _speak(
        '${match.intersection}: ${p.riskLevel.toLowerCase()} risk '
        'today, about ${p.dailyPrediction.round()} tickets expected.'
        '$hourly',
      );
    } catch (_) {
      await _speak(
        'I found ${match.intersection} but could not load its risk.',
      );
    }
  }

  Future<void> _answerSafestLeave() async {
    _setPhase(VoicePhase.thinking);
    try {
      final saved = _data.saved();
      if (saved.isEmpty) {
        await _speak(
          'Save your route cameras first, then I can pick the '
          'safest time to leave.',
        );
        return;
      }
      final preds = <String, Prediction>{};
      for (final s in saved) {
        try {
          preds[s.cameraId] = await _data.predict(s.cameraId);
        } catch (_) {
          // Skipped, not zero — safestDepartureHour handles gaps.
        }
      }
      final safest = safestDepartureHour(
        predictions: preds,
        cameraIds: saved.map((s) => s.cameraId).toList(),
        currentHour: DateTime.now().hour,
      );
      if (safest == null) {
        await _speak('I could not load hourly estimates right now.');
        return;
      }
      await _speak(
        'Safest time to leave: ${_hourLabel(safest.hour)}, '
        'based on hourly estimates for your '
        '${safest.cameraCount} saved cameras.',
      );
    } catch (_) {
      await _speak('I could not work that out right now. Try again.');
    }
  }

  Future<void> _answerDigest() async {
    _setPhase(VoicePhase.thinking);
    try {
      await _speak(await _data.digestText());
    } catch (_) {
      await _speak('I could not load your digest right now.');
    }
  }

  static String _hourLabel(int hour) {
    if (hour == 0) return 'midnight';
    if (hour == 12) return 'noon';
    if (hour < 12) return '$hour in the morning';
    return '${hour - 12} in the evening';
  }

  static double _haversineM(
    double lat1,
    double lng1,
    double lat2,
    double lng2,
  ) {
    const r = 6371000.0;
    final dLat = (lat2 - lat1) * math.pi / 180;
    final dLng = (lng2 - lng1) * math.pi / 180;
    final a =
        math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * math.pi / 180) *
            math.cos(lat2 * math.pi / 180) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    return 2 * r * math.asin(math.sqrt(a));
  }

  /// Inert service for widget tests that only need the Settings
  /// section to render: no recognizer, no speech, no data.
  factory VoiceCommandService.inert() => VoiceCommandService(
    engine: _InertVoiceEngine(),
    tts: _InertTts(),
    data: _InertVoiceData(),
  );

  @override
  void dispose() {
    _disposed = true;
    _confirmationTimer?.cancel();
    _confirmationTimer = null;
    _confirmationRequest = null;
    unawaited(_sub?.cancel());
    unawaited(_engine.stopCommand());
    if (_wakeEnabled) unawaited(_engine.stopWake());
    super.dispose();
  }
}

class _InertVoiceEngine implements VoiceInputEngine {
  @override
  Stream<VoiceInputEvent> get events => const Stream.empty();
  @override
  Future<bool> isAvailable() async => false;
  @override
  Future<bool> requestPermission() async => false;
  @override
  Future<bool> startCommand() async => false;
  @override
  Future<void> stopCommand() async {}
  @override
  Future<bool> startWake() async => false;
  @override
  Future<void> stopWake() async {}
}

class _InertTts implements TtsEngine {
  @override
  Future<void> speak(String text) async {}
  @override
  Future<void> stop() async {}
}

class _InertVoiceData implements VoiceDataSource {
  @override
  Future<List<Intersection>> cameras() async => const [];
  @override
  Future<Prediction> predict(String cameraId) => throw StateError('inert');
  @override
  Future<({double latitude, double longitude})?> position() async => null;
  @override
  List<SavedIntersection> saved() => const [];
  @override
  Future<String> digestText() async => '';
}
