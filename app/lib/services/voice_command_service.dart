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
import 'brain_service.dart';
import 'route_risk.dart';
import 'saved_service.dart';
import 'spoken_alert_service.dart';
import 'voice_command_parser.dart';

/// Events from the native recognizer.
sealed class VoiceInputEvent {
  const VoiceInputEvent();
}

class VoicePartial extends VoiceInputEvent {
  const VoicePartial(this.text);
  final String text;
}

class VoiceFinal extends VoiceInputEvent {
  const VoiceFinal(this.text);
  final String text;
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
  const VoiceWake(this.trailingCommand);
  final String trailingCommand;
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
class PlatformVoiceInputEngine implements VoiceInputEngine {
  PlatformVoiceInputEngine({
    MethodChannel? methods,
    EventChannel? eventsChannel,
  }) : _methods = methods ?? const MethodChannel('redunator/voice'),
       _eventsChannel =
           eventsChannel ?? const EventChannel('redunator/voice_events');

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
          return VoiceFinal((m['text'] ?? '').toString());
        case 'wake':
          return VoiceWake((m['text'] ?? '').toString());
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

  @override
  Future<bool> startCommand() => _callBool('startCommand');

  @override
  Future<void> stopCommand() async {
    try {
      await _methods.invokeMethod<void>('stopCommand');
    } catch (_) {}
  }

  @override
  Future<bool> startWake() => _callBool('startWake');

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

class VoiceCommandService extends ChangeNotifier {
  VoiceCommandService({
    required this._engine,
    required this._tts,
    required this._data,
    this.onReportTicket,
    this.enabled = false,
    this.brain,
  }) {
    _sub = _engine.events.listen(_onEvent);
  }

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

  VoicePhase _phase = VoicePhase.idle;
  VoicePhase get phase => _phase;

  bool _wakeEnabled = false;
  bool get wakeEnabled => _wakeEnabled;

  String _lastSpoken = '';
  String get lastSpoken => _lastSpoken;

  String _lastHeard = '';
  String get lastHeard => _lastHeard;

  CameraMatch? _pendingMatch;

  /// Validated brain plan waiting for spoken yes/no. Mutually
  /// exclusive with [_pendingMatch].
  BrainProposal? _pendingBrainPlan;

  /// Bumped when the driver barges in during brain thinking, so
  /// a late brain answer is dropped instead of spoken.
  int _brainGeneration = 0;
  StreamSubscription<VoiceInputEvent>? _sub;
  bool _disposed = false;

  void _setPhase(VoicePhase p) {
    _phase = p;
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
        // Barge-in: cut the speech. A plan whose readback was
        // cut is cancelled too — the driver never heard it, so
        // a later "yes" must not execute it.
        await _tts.stop();
        _pendingBrainPlan = null;
        _setPhase(VoicePhase.idle);
        return;
      case VoicePhase.listening:
      case VoicePhase.confirming:
        await _engine.stopCommand();
        _pendingMatch = null;
        _pendingBrainPlan = null;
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
    if (!await _engine.isAvailable()) {
      await _speak(
        'Voice recognition is not available on this phone. '
        'Everything still works by touch.',
      );
      return;
    }
    if (!await _engine.requestPermission()) {
      await _speak(
        'Redunator needs microphone permission for voice commands. '
        'You can allow it in Settings. Nothing is recorded or sent '
        'anywhere.',
      );
      return;
    }
    // The wake loop and a command session share one recognizer;
    // wake pauses while a command runs, resumes after.
    if (_wakeEnabled) await _engine.stopWake();
    _setPhase(confirming ? VoicePhase.confirming : VoicePhase.listening);
    final started = await _engine.startCommand();
    if (!started) {
      _setPhase(VoicePhase.idle);
      await _speak('I could not start listening. Try again.');
      await _resumeWakeIfEnabled();
    }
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
      case VoiceFinal(:final text):
        unawaited(_handleTranscript(text));
      case VoiceWake(:final trailingCommand):
        unawaited(_handleWake(trailingCommand));
      case VoiceInputError(:final code, :final message):
        unawaited(_handleError(code, message));
      case VoiceListeningChanged():
        break;
    }
  }

  Future<void> _handleWake(String trailingCommand) async {
    if (!enabled || !_wakeEnabled) return;
    if (_phase == VoicePhase.speaking) {
      // Barge-in by wake word: cut speech, then listen. A plan
      // whose readback was cut is cancelled with it.
      await _tts.stop();
      _pendingBrainPlan = null;
      _setPhase(VoicePhase.idle);
    }
    if (trailingCommand.trim().isEmpty) {
      await _speak('Yes?');
      await _listen();
    } else {
      await _handleTranscript(trailingCommand);
    }
  }

  Future<void> _handleError(String code, String message) async {
    if (_phase == VoicePhase.idle) return; // wake-loop noise
    _pendingMatch = null;
    _pendingBrainPlan = null;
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

  Future<void> _handleTranscript(String transcript) async {
    _lastHeard = transcript;
    // Echo guard: never obey our own spoken reply picked up by the
    // mic (e.g. "stop" inside a longer sentence we just said).
    final heard = normalizeVoiceText(transcript);
    if (_lastSpoken.isNotEmpty &&
        heard.isNotEmpty &&
        normalizeVoiceText(_lastSpoken).contains(heard) &&
        heard.split(' ').length > 2) {
      _setPhase(VoicePhase.idle);
      await _resumeWakeIfEnabled();
      return;
    }
    final confirming = _phase == VoicePhase.confirming;
    final command = parseVoiceCommand(
      transcript,
      awaitingConfirmation: confirming,
    );
    await execute(command);
  }

  /// Executes one parsed command. Public for tests.
  Future<void> execute(VoiceCommand command) async {
    switch (command.kind) {
      case VoiceCommandKind.stop:
        await _tts.stop();
        _pendingMatch = null;
        _pendingBrainPlan = null;
        _brainGeneration++;
        _setPhase(VoicePhase.idle);
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.repeat:
        if (_lastSpoken.isEmpty) {
          await _speak('Nothing to repeat yet.');
        } else {
          await _speak(_lastSpoken);
        }
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.help:
        await _speak(kVoiceHelpText);
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.confirmYes:
        final plan = _pendingBrainPlan;
        _pendingBrainPlan = null;
        if (plan != null) {
          await _executeBrainPlan(plan);
          await _resumeWakeIfEnabled();
          return;
        }
        final match = _pendingMatch;
        _pendingMatch = null;
        if (match == null) {
          await _speak(kVoiceUnknownText);
        } else {
          await _answerRisk(match);
        }
        await _resumeWakeIfEnabled();
      case VoiceCommandKind.confirmNo:
        final hadPlan = _pendingBrainPlan != null;
        _pendingBrainPlan = null;
        _pendingMatch = null;
        await _speak(
          hadPlan
              ? 'Okay, cancelled. Nothing was done.'
              : 'Okay, cancelled. Say the intersection again, '
                    'like risk at State and 79th.',
        );
        await _resumeWakeIfEnabled();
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
        // Fallback: speech the deterministic parser cannot
        // handle goes to the brain when one is configured, with
        // a spoken handoff. Without a brain, the plain guidance
        // it has always given — behavior unchanged.
        final brainService = brain;
        if (brainService != null &&
            brainService.enabled &&
            command.rawText.trim().isNotEmpty &&
            await brainService.isConfigured()) {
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
    if (!await brainService.isConfigured()) {
      await _speak(explicit ? kBrainUnconfiguredText : kVoiceUnknownText);
      await _resumeWakeIfEnabled();
      return;
    }
    final generation = ++_brainGeneration;
    await _speak('Let me think about that.');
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
    if (proposal.isEmpty || !proposal.needsConfirmation) {
      // Read-only (or nothing usable): readback carries any
      // dropped-step report; answers follow immediately.
      final readback = proposal.readback();
      if (readback.isNotEmpty) await _speak(readback);
      if (!proposal.isEmpty) await _executeBrainPlan(proposal);
      await _resumeWakeIfEnabled();
      return;
    }
    // Consequential: read the plan back and wait for yes/no.
    // Nothing executes on refusal, timeout, or barge-in.
    _pendingBrainPlan = proposal;
    _pendingMatch = null;
    await _speak(proposal.readback());
    if (_pendingBrainPlan == proposal) {
      await _listen(confirming: true);
    }
  }

  Future<void> _executeBrainPlan(BrainProposal proposal) async {
    final brainService = brain;
    if (brainService == null) return;
    _setPhase(VoicePhase.thinking);
    final lines = await brainService.execute(proposal);
    // One spoken summary, short enough for driving. Individual
    // results are in the action log.
    await _speak(lines.join(' '));
  }

  Future<void> _speak(String text) async {
    _lastSpoken = text;
    _setPhase(VoicePhase.speaking);
    await _tts.speak(text);
    if (_phase == VoicePhase.speaking) _setPhase(VoicePhase.idle);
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
      // Close call: ask, never guess silently.
      _pendingMatch = top;
      await _speak('Did you mean ${top.intersection}? Say yes or no.');
      await _listen(confirming: true);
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
