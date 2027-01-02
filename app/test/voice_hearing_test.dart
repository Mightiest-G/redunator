// Freda hearing improvements (Gabriel, 2027-01-01):
// personal voice lexicon learned from repeat-back yes/no
// corrections, ambient noise profiles adjusting repeat-back
// bars, privacy-safe calibration log, fuzzy echo guard, and
// screen-context biasing phrases. All on-device; the
// calibration export is counts only.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:redunator/services/spoken_alert_service.dart';
import 'package:redunator/services/voice_command_parser.dart';
import 'package:redunator/services/voice_command_service.dart';
import 'package:redunator/services/voice_hearing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeEngine implements VoiceInputEngine, VoiceBiasingPhraseSink {
  final _c = StreamController<VoiceInputEvent>.broadcast();
  final List<List<String>> biasingPushes = [];
  void emit(VoiceInputEvent e) => _c.add(e);
  @override
  Stream<VoiceInputEvent> get events => _c.stream;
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
  @override
  Future<void> setBiasingPhrases(
    List<String> phrases, {
    String? noiseProfile,
  }) async => biasingPushes.add(phrases);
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
  final t0 = DateTime(2027, 1, 1, 12);

  group('personal voice lexicon (pure)', () {
    test('learns, applies whole-phrase only, trusts at two', () {
      final lexicon = PersonalVoiceLexicon();
      expect(
        lexicon.learn(
          'watch my root at 7 weekdays',
          'watch my route at 7 weekdays',
          at: t0,
        ),
        isTrue,
      );
      final hit = lexicon.apply(
        'Hey Freda, watch my root at 7 weekdays',
        at: t0,
      );
      expect(hit?.intended, 'watch my route at 7 weekdays');
      expect(hit?.trusted, isFalse);
      // Part of a longer sentence is never rewritten.
      expect(
        lexicon.apply('please watch my root at 7 weekdays now', at: t0),
        isNull,
      );
      lexicon.learn(
        'watch my root at 7 weekdays',
        'watch my route at 7 weekdays',
        at: t0,
      );
      expect(
        lexicon.apply('watch my root at 7 weekdays', at: t0)?.trusted,
        isTrue,
      );
    });

    test('yes/no/stop and unknown intended are never learned', () {
      final lexicon = PersonalVoiceLexicon();
      expect(lexicon.learn('guess', 'yes', at: t0), isFalse);
      expect(lexicon.learn('yes', 'nearest camera', at: t0), isFalse);
      expect(lexicon.learn('top', 'stop', at: t0), isFalse);
      expect(lexicon.learn('stop', 'nearest camera', at: t0), isFalse);
      expect(lexicon.learn('flibberty', 'gibbet nonsense', at: t0), isFalse);
      expect(lexicon.isEmpty, isTrue);
    });

    test('rejection un-teaches; new correction resets trust', () {
      final lexicon = PersonalVoiceLexicon();
      lexicon.learn('near a cam or a', 'nearest camera', at: t0);
      lexicon.learn('near a cam or a', 'nearest camera', at: t0);
      lexicon.recordRejection('near a cam or a', at: t0);
      expect(lexicon.apply('near a cam or a', at: t0)?.trusted, isFalse);
      lexicon.recordRejection('near a cam or a', at: t0);
      expect(lexicon.apply('near a cam or a', at: t0), isNull);

      lexicon.learn('read my die jest', 'read my digest', at: t0);
      lexicon.learn('read my die jest', 'read my digest', at: t0);
      lexicon.learn('read my die jest', 'nearest camera', at: t0);
      final hit = lexicon.apply('read my die jest', at: t0);
      expect(hit?.intended, 'nearest camera');
      expect(hit?.trusted, isFalse);
    });

    test('cap prunes least-confirmed stalest; age prunes unused', () {
      final lexicon = PersonalVoiceLexicon(
        maxEntries: 2,
        maxAge: const Duration(days: 30),
      );
      lexicon.learn('aaa bbb', 'nearest camera', at: t0);
      lexicon.learn('ccc ddd', 'read my digest', at: t0);
      lexicon.learn('ccc ddd', 'read my digest', at: t0);
      lexicon.learn(
        'eee fff',
        'safest time to leave',
        at: t0.add(const Duration(minutes: 1)),
      );
      expect(lexicon.length, 2);
      expect(lexicon.apply('aaa bbb', at: t0), isNull);
      lexicon.prune(at: t0.add(const Duration(days: 31)));
      expect(lexicon.isEmpty, isTrue);
    });

    test('loadJson is tolerant and merges, never clobbers', () {
      final lexicon = PersonalVoiceLexicon();
      lexicon.learn('watch my root', 'watch my route', at: t0);
      lexicon.loadJson([
        'garbage',
        {'mishear': 'guess', 'intended': 'yes', 'count': 5},
        {
          'mishear': 'near a cam or a',
          'intended': 'nearest camera',
          'count': 2,
          'created_at': t0.millisecondsSinceEpoch,
          'last_used_at': t0.millisecondsSinceEpoch,
        },
      ], at: t0);
      expect(lexicon.length, 2);
      expect(lexicon.apply('near a cam or a', at: t0)?.trusted, isTrue);
      expect(lexicon.apply('watch my root', at: t0), isNotNull);
    });
  });

  group('noise profiles (pure)', () {
    test('bands auto-select from RMS history', () {
      final tracker = VoiceNoiseTracker();
      expect(tracker.profile(at: t0), VoiceNoiseProfile.quiet);
      tracker.addSample(0.5, at: t0);
      expect(tracker.profile(at: t0), VoiceNoiseProfile.quiet);
      tracker.clear();
      tracker.addSample(3, at: t0);
      expect(tracker.profile(at: t0), VoiceNoiseProfile.road);
      tracker.clear();
      tracker.addSample(6.5, at: t0);
      expect(tracker.profile(at: t0), VoiceNoiseProfile.car);
      tracker.clear();
      tracker.addSample(9.5, at: t0);
      expect(tracker.profile(at: t0), VoiceNoiseProfile.radio);
    });

    test('bursty loud reads radio, steady loud reads car', () {
      final bursty = VoiceNoiseTracker();
      for (final rms in [4.0, 9.0, 4.5, 9.5, 5.0]) {
        bursty.addSample(rms, at: t0);
      }
      expect(bursty.profile(at: t0), VoiceNoiseProfile.radio);
      final steady = VoiceNoiseTracker();
      for (final rms in [6.0, 6.4, 6.1, 6.3]) {
        steady.addSample(rms, at: t0);
      }
      expect(steady.profile(at: t0), VoiceNoiseProfile.car);
    });

    test('one spike does not flip the profile; old samples expire', () {
      final tracker = VoiceNoiseTracker();
      for (final rms in [0.0, 0.5, 12.0, 0.2]) {
        tracker.addSample(rms, at: t0);
      }
      expect(tracker.profile(at: t0), VoiceNoiseProfile.quiet);
      tracker.clear();
      tracker.addSample(9.5, at: t0);
      expect(
        tracker.profile(at: t0.add(const Duration(minutes: 4))),
        VoiceNoiseProfile.quiet,
      );
    });

    test('thresholds: repeat-back bar rises, yes bar falls', () {
      final quiet = VoiceHearingThresholds.forProfile(VoiceNoiseProfile.quiet);
      expect(quiet.repeatBackBelow, kVoiceLowConfidence);
      expect(quiet.yesBelow, kVoiceYesConfidence);
      final radio = VoiceHearingThresholds.forProfile(VoiceNoiseProfile.radio);
      expect(radio.repeatBackBelow, greaterThan(quiet.repeatBackBelow));
      expect(radio.yesBelow, lessThan(quiet.yesBelow));
      expect(
        VoiceHearingThresholds.forProfile(VoiceNoiseProfile.car)
            .repeatBackBelow,
        0.65,
      );
    });
  });

  group('calibration log (pure, privacy-safe)', () {
    test('records carry no transcript or location fields', () {
      final log = VoiceCalibrationLog();
      log.record(
        kind: 'brainRequest',
        confidence: 0.3,
        ambient: VoiceNoiseProfile.car,
        outcome: VoiceHearingOutcome.repeatBackAsked,
        at: t0,
      );
      final json = log.entries.single.toJson();
      expect(json.keys.toSet(), {
        'kind',
        'bucket',
        'ambient',
        'outcome',
        'day',
        'engine',
      });
      expect(json['bucket'], 'low');
      expect(json['ambient'], 'car');
    });

    test('buckets align to the bars; summary is counts only', () {
      expect(voiceConfidenceBucket(null), VoiceConfidenceBucket.unknown);
      expect(voiceConfidenceBucket(0.2), VoiceConfidenceBucket.veryLow);
      expect(voiceConfidenceBucket(0.4), VoiceConfidenceBucket.low);
      expect(voiceConfidenceBucket(0.6), VoiceConfidenceBucket.middling);
      expect(voiceConfidenceBucket(0.9), VoiceConfidenceBucket.high);
      final log = VoiceCalibrationLog(maxEntries: 3);
      for (var i = 0; i < 5; i++) {
        log.record(
          kind: 'nearestCamera',
          confidence: 0.9,
          ambient: VoiceNoiseProfile.quiet,
          outcome: VoiceHearingOutcome.acted,
          at: t0,
        );
      }
      expect(log.length, 3);
      expect(log.summaryCounts(), {'android|nearestCamera|high|quiet|acted': 3});
      final exported = jsonDecode(log.exportSummaryJson()) as Map;
      expect(exported['total'], 3);
    });
  });

  group('echo guard (pure)', () {
    const guard = VoiceEchoGuard();
    const spoken =
        'It is noisy, so I want to be sure. I heard: watch my '
        'route at 7 weekdays. Is that right? Say yes or no.';

    test('fuzzy overlap catches a garbled echo', () {
      expect(
        guard.isEcho(
          heardText: 'watch my rout at 7 weekdaze',
          lastSpoken: spoken,
          spokenAt: t0,
          now: t0.add(const Duration(seconds: 3)),
        ),
        isTrue,
      );
      expect(guard.tokenOverlap('watch my route at 7 weekdays', spoken), 1.0);
    });

    test('window, short answers, and confirmed bypass', () {
      expect(
        guard.isEcho(
          heardText: 'watch my route at 7 weekdays',
          lastSpoken: spoken,
          spokenAt: t0,
          now: t0.add(const Duration(minutes: 2)),
        ),
        isFalse,
      );
      expect(
        guard.isEcho(
          heardText: 'yes',
          lastSpoken: spoken,
          spokenAt: t0,
          now: t0,
        ),
        isFalse,
      );
      expect(
        guard.isEcho(
          heardText: 'watch my route at 7 weekdays',
          lastSpoken: spoken,
          spokenAt: t0,
          now: t0,
          confirmed: true,
        ),
        isFalse,
      );
      expect(
        guard.isEcho(
          heardText: 'nearest camera please',
          lastSpoken: spoken,
          spokenAt: t0,
          now: t0,
        ),
        isFalse,
      );
    });
  });

  group('biasing phrases (pure)', () {
    test('pending decision answers come first', () {
      final phrases = buildVoiceBiasingPhrases(
        const VoiceScreenContext(
          pendingDecision: VoicePendingDecision.yesNo,
          savedRouteNames: ['South run'],
        ),
      );
      expect(phrases.first, 'yes');
      expect(phrases, contains('check my South run route'));
      expect(phrases, contains('nearest camera'));
    });

    test('route choice, safer choice, saved tab, dedupe and cap', () {
      final routePhrases = buildVoiceBiasingPhrases(
        const VoiceScreenContext(
          currentTab: 'saved',
          pendingDecision: VoicePendingDecision.routeChoice,
          pendingOptions: ['South run', 'South run'],
          savedRouteNames: ['South run'],
          savedCameraNames: ['State and 79th'],
        ),
      );
      expect(routePhrases.where((p) => p == 'South run').length, 1);
      expect(routePhrases, contains('remove my South run route'));
      expect(routePhrases, contains('risk at State and 79th'));
      final safer = buildVoiceBiasingPhrases(
        const VoiceScreenContext(
          pendingDecision: VoicePendingDecision.saferChoice,
        ),
      );
      expect(safer.first, 'safer');
      expect(safer, contains('keep original route'));
      final capped = buildVoiceBiasingPhrases(
        VoiceScreenContext(
          savedRouteNames: [for (var i = 0; i < 30; i++) 'Route $i'],
        ),
        maxPhrases: 20,
      );
      expect(capped.length, 20);
    });
  });

  group('hearing store persistence', () {
    test('lexicon + calibration round-trip on-device, clear wipes', () async {
      SharedPreferences.setMockInitialValues({});
      final store = VoiceHearingStore();
      store.lexicon.learn('watch my root', 'watch my route', at: t0);
      store.calibration.record(
        kind: 'brainRequest',
        confidence: 0.3,
        ambient: VoiceNoiseProfile.car,
        outcome: VoiceHearingOutcome.confirmed,
        at: t0,
      );
      await store.save();
      final restored = VoiceHearingStore();
      await restored.load();
      expect(restored.lexicon.apply('watch my root', at: t0), isNotNull);
      expect(restored.calibration.length, 1);
      await restored.clearAll();
      final afterClear = VoiceHearingStore();
      await afterClear.load();
      expect(afterClear.lexicon.isEmpty, isTrue);
      expect(afterClear.calibration.length, 0);
    });
  });

  group('service wiring', () {
    late _FakeEngine engine;
    late _FakeTts tts;
    late VoiceHearingStore hearing;
    late DateTime now;
    late VoiceCommandService service;

    setUp(() {
      engine = _FakeEngine();
      tts = _FakeTts();
      hearing = VoiceHearingStore(persist: false);
      now = t0;
      service = VoiceCommandService(
        engine: engine,
        tts: tts,
        data: _FakeData(),
        enabled: true,
        hearing: hearing,
        now: () => now,
      );
    });
    tearDown(() => service.dispose());

    test('no then correction teaches mishear -> intended; '
        'trusted mapping skips repeat-back', () async {
      // Heard wrong, repeat-back, driver says no.
      engine.emit(
        const VoiceFinal('watch my root at 7 weekdays', confidence: 0.3),
      );
      await pumpEventQueue();
      expect(service.confirmationRequest, isNotNull);
      engine.emit(const VoiceFinal('no', confidence: 0.9));
      await pumpEventQueue();
      expect(hearing.lexicon.isEmpty, isTrue);
      // Driver says it again, clearly: that is the correction.
      engine.emit(
        const VoiceFinal('watch my route at 7 weekdays', confidence: 0.9),
      );
      await pumpEventQueue();
      final hit = hearing.lexicon.apply('watch my root at 7 weekdays');
      expect(hit?.intended, 'watch my route at 7 weekdays');
      expect(hit?.trusted, isFalse);
      // Same mishear again at low confidence: repeat-back
      // now reads the intended words; yes makes it trusted.
      engine.emit(
        const VoiceFinal('watch my root at 7 weekdays', confidence: 0.3),
      );
      await pumpEventQueue();
      expect(
        tts.spoken.last,
        contains('I heard: watch my route at 7 weekdays'),
      );
      engine.emit(const VoiceFinal('yes', confidence: 0.9));
      await pumpEventQueue();
      expect(
        hearing.lexicon.apply('watch my root at 7 weekdays')?.trusted,
        isTrue,
      );
      // Trusted: same mishear at low confidence acts at once
      // (no brain in harness, so the plain brain answer).
      engine.emit(
        const VoiceFinal('watch my root at 7 weekdays', confidence: 0.3),
      );
      await pumpEventQueue();
      expect(service.confirmationRequest, isNull);
      expect(tts.spoken.last, contains('brain'));
    });

    test('yes confirmations teach identity until trusted', () async {
      for (var i = 0; i < 2; i++) {
        engine.emit(
          const VoiceFinal('watch my route at 7 weekdays', confidence: 0.3),
        );
        await pumpEventQueue();
        expect(service.confirmationRequest, isNotNull, reason: 'round $i');
        engine.emit(const VoiceFinal('yes', confidence: 0.9));
        await pumpEventQueue();
      }
      engine.emit(
        const VoiceFinal('watch my route at 7 weekdays', confidence: 0.3),
      );
      await pumpEventQueue();
      expect(service.confirmationRequest, isNull);
      expect(tts.spoken.last, contains('brain'));
    });

    test('noise profile raises repeat-back bar, lowers yes bar', () async {
      // Loud ambient history from read-only asks.
      for (var i = 0; i < 3; i++) {
        engine.emit(
          const VoiceFinal(
            'nearest camera',
            confidence: 0.9,
            ambientRmsDb: 9.5,
          ),
        );
        await pumpEventQueue();
      }
      expect(service.noiseProfile, VoiceNoiseProfile.radio);
      // 0.68 would act in quiet; in radio noise it asks.
      engine.emit(
        const VoiceFinal(
          'watch my route at 7 weekdays',
          confidence: 0.68,
          ambientRmsDb: 9.5,
        ),
      );
      await pumpEventQueue();
      expect(service.confirmationRequest, isNotNull);
      // Yes at 0.27: below the quiet yes bar (would
      // re-prompt), above the radio yes bar (accepts).
      engine.emit(const VoiceFinal('yes', confidence: 0.27, ambientRmsDb: 9.5));
      await pumpEventQueue();
      expect(service.confirmationRequest, isNull);
      expect(tts.spoken.last, contains('brain'));
    });

    test('echo of spoken help is ignored inside the window only', () async {
      await service.execute(const VoiceCommand(VoiceCommandKind.help));
      final spokenAfterHelp = tts.spoken.length;
      engine.emit(
        const VoiceFinal('watch my route at 7 on weekdays', confidence: 0.9),
      );
      await pumpEventQueue();
      expect(tts.spoken.length, spokenAfterHelp);
      expect(
        service.calibrationSummary().keys.any(
          (k) => k.endsWith('|echoIgnored'),
        ),
        isTrue,
      );
      // Same words after the window are the driver talking.
      now = now.add(const Duration(seconds: 31));
      engine.emit(
        const VoiceFinal('watch my route at 7 on weekdays', confidence: 0.9),
      );
      await pumpEventQueue();
      expect(tts.spoken.length, greaterThan(spokenAfterHelp));
    });

    test('deterministic command right after help still acts', () async {
      await service.execute(const VoiceCommand(VoiceCommandKind.help));
      engine.emit(const VoiceFinal('read my digest', confidence: 0.9));
      await pumpEventQueue();
      expect(service.confirmationRequest, isNull);
      // Digest answered (empty fake digest speaks empty text,
      // but something was spoken past the help text).
      expect(tts.spoken.last, isNot(contains('You can say')));
    });

    test('biasing follows screen context and pending decision', () async {
      service.setScreenContext(
        currentTab: 'saved',
        savedRouteNames: ['South run'],
        savedCameraNames: ['State and 79th'],
      );
      await pumpEventQueue();
      expect(engine.biasingPushes, isNotEmpty);
      expect(engine.biasingPushes.last, contains('check my South run route'));
      expect(engine.biasingPushes.last, contains('remove my South run route'));
      // Pending repeat-back: yes/no bias first.
      engine.emit(
        const VoiceFinal('watch my route at 7 weekdays', confidence: 0.3),
      );
      await pumpEventQueue();
      expect(service.confirmationRequest, isNotNull);
      expect(service.biasingPhrases.first, 'yes');
      expect(service.biasingPhrases, contains('no'));
    });

    test('calibration summary has outcomes, never transcripts', () async {
      engine.emit(
        const VoiceFinal('watch my route at 7 weekdays', confidence: 0.3),
      );
      await pumpEventQueue();
      engine.emit(const VoiceFinal('yes', confidence: 0.9));
      await pumpEventQueue();
      final summary = service.calibrationSummary();
      expect(summary.keys.any((k) => k.contains('repeatBackAsked')), isTrue);
      expect(summary.keys.any((k) => k.contains('confirmed')), isTrue);
      final exported = hearing.calibration.exportSummaryJson();
      expect(exported, isNot(contains('weekdays')));
      expect(exported, isNot(contains('route at')));
    });
  });
}
