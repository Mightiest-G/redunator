// AI brain Phase 1 (2026-12-15): vocabulary + validator +
// confirm/undo + brain settings + mock brain, end to end with a
// fake transport (the mock brain) and a fake host. No real key,
// no network, no Fish Audio.
//
// Covered, per Gabriel's approval:
//  (a) valid multi-step plan -> readback -> confirm -> executes
//  (b) invalid camera / invented field / out-of-range time ->
//      dropped + reported, one repair re-ask
//  (c) confirmation refusal -> nothing executes
//  (d) undo restores prior state (and walks back a plan)
//  (e) brain timeout / unconfigured -> plain spoken error
//  (f) deterministic commands unchanged, never wake the brain
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart'; // ignore: deprecated_member_use
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:redunator/api/client.dart';
import 'package:redunator/api/geocoding.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/api/routing.dart';
import 'package:redunator/screens/settings_screen.dart';
import 'package:redunator/services/area_watch_service.dart';
import 'package:redunator/services/background_alerts.dart';
import 'package:redunator/services/brain_action.dart';
import 'package:redunator/services/brain_client.dart';
import 'package:redunator/services/brain_executor.dart';
import 'package:redunator/services/brain_local.dart';
import 'package:redunator/services/brain_planner.dart';
import 'package:redunator/services/brain_service.dart';
import 'package:redunator/services/morning_digest.dart';
import 'package:redunator/services/proximity_service.dart';
import 'package:redunator/services/saved_route_service.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:redunator/services/settings_service.dart';
import 'package:redunator/services/sound_service.dart';
import 'package:redunator/services/spoken_alert_service.dart';
import 'package:redunator/services/subscription_service.dart';
import 'package:redunator/services/voice_command_parser.dart';
import 'package:redunator/services/voice_command_service.dart';
import 'package:redunator/services/widget_service.dart';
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
];

BrainValidationContext _context({
  Set<String> saved = const {'1'},
  List<String> watch = const ['COLUMBUS AND ILLINOIS'],
}) => BrainValidationContext(
  cameras: _cameras
      .map((c) => (cameraId: c.cameraId, intersection: c.intersection))
      .toList(),
  savedCameraIds: saved,
  watchAreaNames: watch,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('vocabulary', () {
    test('exactly the Phase 1+2 actions, no spend/send/share/delete', () {
      final wires = kBrainActionSpecs.map((s) => s.wire).toSet();
      expect(wires, {
        'set_digest_time',
        'save_camera',
        'remove_saved_camera',
        'set_alert',
        'watch_area',
        'stop_watch',
        'report_ticket',
        'explain_risk',
        'safest_departure',
        'read_digest',
        'nearest_camera',
        'risk_at',
        'plan_departure',
        'set_departure_alert',
        'save_route',
        'check_route',
        'rename_route',
        'remove_route',
        'set_setting',
        'check_conditions',
        'camera_status',
        'report_camera',
        'watch_route',
        'stop_route_watch',
      });
      for (final banned in [
        'spend',
        'pay',
        'send',
        'share',
        'delete',
        'buy',
        'transfer',
      ]) {
        expect(
          wires.any((w) => w.contains(banned)),
          isFalse,
          reason: 'vocabulary must not contain a $banned verb',
        );
      }
    });

    test('consequential vs read-only split', () {
      bool consequential(String wire) => brainSpecForWire(wire)!.consequential;
      for (final wire in [
        'set_digest_time',
        'save_camera',
        'remove_saved_camera',
        'set_alert',
        'watch_area',
        'stop_watch',
        'report_ticket',
        'plan_departure',
        'set_departure_alert',
        'save_route',
        'rename_route',
        'remove_route',
        'set_setting',
      ]) {
        expect(consequential(wire), isTrue, reason: wire);
      }
      for (final wire in [
        'explain_risk',
        'safest_departure',
        'read_digest',
        'nearest_camera',
        'risk_at',
        'check_route',
      ]) {
        expect(consequential(wire), isFalse, reason: wire);
      }
    });

    test('prompt vocabulary is generated from the specs', () {
      final prompt = brainVocabularyPrompt();
      for (final spec in kBrainActionSpecs) {
        expect(prompt, contains('"${spec.wire}"'));
      }
      expect(brainSystemPrompt(), contains('{"actions"'));
    });
  });

  group('validator', () {
    test('valid multi-step plan resolves real cameras', () {
      final result = validateBrainPlan([
        {'action': 'save_camera', 'camera': 'Cicero and I55'},
        {'action': 'set_digest_time', 'hour': 6, 'minute': 30},
        {
          'action': 'watch_area',
          'camera': 'COLUMBUS AND ILLINOIS',
          'radius_m': 500,
        },
        {'action': 'explain_risk', 'camera': 'STATE AND 79TH'},
      ], _context());
      expect(result.dropped, isEmpty);
      expect(result.actions.length, 4);
      expect(result.actions[0].cameraId, '2');
      expect(result.actions[0].cameraName, 'CICERO AND I55');
      expect(result.needsConfirmation, isTrue);
    });

    test('invalid camera dropped with closest real camera named', () {
      final result = validateBrainPlan([
        {'action': 'save_camera', 'camera': 'State and 79th Street West'},
        {'action': 'save_camera', 'camera': 'MADISON AND WACKER'},
      ], _context());
      // First may fuzzy-resolve confidently; second must drop.
      expect(result.dropped.any((d) => d.reason.contains('MADISON')), isTrue);
      expect(
        result.actions.any((a) => a.cameraName!.contains('MADISON')),
        isFalse,
      );
    });

    test('ambiguous camera name dropped, never guessed', () {
      final result = validateBrainPlan([
        {'action': 'risk_at', 'camera': 'STATE'},
      ], _context());
      expect(result.actions, isEmpty);
      expect(result.dropped.single.reason, contains('no real camera'));
    });

    test('invented field dropped', () {
      final result = validateBrainPlan([
        {
          'action': 'save_camera',
          'camera': 'STATE AND 79TH',
          'notify_friends': true,
        },
      ], _context());
      expect(result.actions, isEmpty);
      expect(result.dropped.single.reason, contains('invented field'));
    });

    test('out-of-range times, radius, and day dropped', () {
      final result = validateBrainPlan([
        {'action': 'set_digest_time', 'hour': 25},
        {'action': 'set_digest_time', 'hour': 7, 'minute': 60},
        {'action': 'set_alert', 'camera': 'STATE AND 79TH', 'hour': -1},
        {'action': 'watch_area', 'camera': 'STATE AND 79TH', 'radius_m': 750},
        {
          'action': 'set_alert',
          'camera': 'STATE AND 79TH',
          'hour': 7,
          'day': 'next week',
        },
        {'action': 'risk_at', 'camera': 'STATE AND 79TH', 'hour': 7.5},
        {'action': 'risk_at', 'camera': 'STATE AND 79TH', 'hour': '7'},
      ], _context());
      expect(result.actions, isEmpty);
      expect(result.dropped.length, 7);
    });

    test('spend/send/share/delete verbs dropped as not in vocabulary', () {
      final result = validateBrainPlan([
        {'action': 'send_money', 'amount': 50},
        {'action': 'share_location'},
        {'action': 'delete_account'},
        {'action': 'send_message', 'text': 'hi'},
      ], _context());
      expect(result.actions, isEmpty);
      expect(result.dropped.length, 4);
      expect(
        result.dropped.every((d) => d.reason.contains('not in the vocabulary')),
        isTrue,
      );
    });

    test('plan capped at 8 steps, extras dropped and reported', () {
      final result = validateBrainPlan([
        for (var i = 0; i < 10; i++) {'action': 'read_digest'},
      ], _context());
      expect(result.actions.length, kBrainMaxPlanSteps);
      expect(result.dropped.length, 2);
      expect(result.dropped.first.reason, contains('8-step limit'));
    });

    test('state checks: remove unsaved, stop unknown watch', () {
      final result = validateBrainPlan([
        {'action': 'remove_saved_camera', 'camera': 'CICERO AND I55'},
        {'action': 'stop_watch', 'area': 'NOWHERE'},
        {'action': 'remove_saved_camera', 'camera': 'STATE AND 79TH'},
        {'action': 'stop_watch', 'area': 'columbus and illinois'},
      ], _context());
      expect(result.actions.length, 2);
      expect(result.dropped.length, 2);
    });

    test('missing required field and non-object steps dropped', () {
      final result = validateBrainPlan([
        {'action': 'save_camera'},
        'save state',
        {'camera': 'STATE AND 79TH'},
      ], _context());
      expect(result.actions, isEmpty);
      expect(result.dropped.length, 3);
    });

    test('parseBrainPlan tolerates fences, rejects garbage', () {
      expect(
        parseBrainPlan('```json\n{"actions": [{"action": "read_digest"}]}\n```')
            .length,
        1,
      );
      expect(parseBrainPlan('[{"action": "read_digest"}]').length, 1);
      expect(parseBrainPlan('{"action": "read_digest"}').length, 1);
      expect(
        () => parseBrainPlan('I think you should drive slower.'),
        throwsFormatException,
      );
      expect(() => parseBrainPlan(''), throwsFormatException);
    });

    test('spokenTime', () {
      expect(spokenTime(0, 0), 'midnight');
      expect(spokenTime(12, 0), 'noon');
      expect(spokenTime(6, 30), '6:30 in the morning');
      expect(spokenTime(19, 0), '7 in the evening');
      expect(spokenTime(12, 30), '12:30 in the afternoon');
    });
  });

  group('parser routing', () {
    test('explicit brain forms', () {
      for (final phrase in [
        'plan my morning',
        'why is State and 79th high',
        'watch Columbus and Illinois',
        'get me home the safest way',
        'save State and 79th',
        'remind me about Cicero and I55 at 7',
        'explain State and 79th',
        'set my digest to 6 30',
        'stop watching Columbus and Illinois',
      ]) {
        expect(
          parseVoiceCommand(phrase).kind,
          VoiceCommandKind.brainRequest,
          reason: phrase,
        );
      }
    });

    test('deterministic commands unchanged, not captured by brain', () {
      expect(
        parseVoiceCommand('nearest camera').kind,
        VoiceCommandKind.nearestCamera,
      );
      expect(
        parseVoiceCommand('risk at State and 79th').kind,
        VoiceCommandKind.riskAt,
      );
      expect(
        parseVoiceCommand('how bad is Cicero and I 55').kind,
        VoiceCommandKind.riskAt,
      );
      expect(
        parseVoiceCommand('what about Columbus and Illinois').kind,
        VoiceCommandKind.riskAt,
      );
      expect(parseVoiceCommand('State and 79th').kind, VoiceCommandKind.riskAt);
      expect(
        parseVoiceCommand('safest time to leave').kind,
        VoiceCommandKind.safestLeave,
      );
      expect(
        parseVoiceCommand('read my digest').kind,
        VoiceCommandKind.readDigest,
      );
      expect(
        parseVoiceCommand('report a ticket').kind,
        VoiceCommandKind.reportTicket,
      );
      expect(
        parseVoiceCommand('play some music').kind,
        VoiceCommandKind.unknown,
      );
    });

    test('undo forms are deterministic', () {
      expect(parseVoiceCommand('undo that').kind, VoiceCommandKind.undoThat);
      expect(
        parseVoiceCommand('hey Freda undo that').kind,
        VoiceCommandKind.undoThat,
      );
      expect(
        parseVoiceCommand('take that back').kind,
        VoiceCommandKind.undoThat,
      );
    });
  });

  group('brain settings', () {
    test('defaults: provider none, brain off', () {
      final settings = AppSettings.withValues();
      expect(settings.brainProvider, BrainProvider.none);
      expect(settings.brainConfig.isUsable, isFalse);
    });

    test('preset fills base URL; config usable with model', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = AppSettings.withValues();
      await settings.setBrainProvider(BrainProvider.api);
      await settings.setBrainPreset('gemini');
      expect(
        settings.brainBaseUrl,
        'https://generativelanguage.googleapis.com/v1beta/openai',
      );
      // Key-only: preset already filled the working model.
      expect(settings.brainModel, 'gemini-3.5-flash-lite');
      expect(settings.brainConfig.effectiveModel, 'gemini-3.5-flash-lite');
      expect(settings.brainConfig.isUsable, isTrue);
      expect(settings.brainConfig.needsKey, isTrue);
      // Key never lands in SharedPreferences.
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys().any((k) => k.contains('key')), isFalse);
    });

    test('key-only setup: Gemini default, model auto-filled', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = AppSettings.withValues();
      expect(settings.brainPresetId, 'gemini');
      await settings.setBrainProvider(BrainProvider.api);
      await settings.setBrainPreset('gemini');
      // No model typing needed: usable with just a key.
      expect(settings.brainConfig.isUsable, isTrue);
      expect(settings.brainConfig.effectiveModel, 'gemini-3.5-flash-lite');
      // Switching preset swaps the default model too.
      await settings.setBrainPreset('openai');
      expect(settings.brainModel, 'gpt-4o-mini');
    });

    test('model name normalization fixes spoken forms', () {
      final gemini = brainPresetById('gemini');
      for (final typed in [
        '3.5 flash',
        'Gemini 3.5 Flash',
        'gemini-3.5-flash',
        'gemini-2.5-flash',
      ]) {
        final r = normalizeBrainModelName(typed, gemini);
        expect(r.model, 'gemini-3.5-flash-lite', reason: typed);
        expect(r.note, isNotNull, reason: typed);
      }
      final ok = normalizeBrainModelName('gemini-3.5-flash-lite', gemini);
      expect(ok.model, 'gemini-3.5-flash-lite');
      expect(ok.note, isNull);
      final spaced = normalizeBrainModelName(
        'GPT 4o Mini',
        brainPresetById('openai'),
      );
      expect(spaced.model, 'gpt-4o-mini');
      expect(spaced.note, isNotNull);
    });

    test('migration corrects stored bad model, keeps preset', () async {
      SharedPreferences.setMockInitialValues({
        'brain_provider': 'api',
        'brain_preset': 'gemini',
        'brain_base_url':
            'https://generativelanguage.googleapis.com/v1beta/openai',
        'brain_model': '3.5 flash',
      });
      final settings = await AppSettings.load();
      expect(settings.brainModel, 'gemini-3.5-flash-lite');
      expect(settings.brainPresetId, 'gemini');
      expect(settings.brainConfig.isUsable, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('brain_model'), 'gemini-3.5-flash-lite');
    });

    test('test brain: connected, bad key, bad model plainly', () async {
      const config = BrainConfig(
        provider: BrainProvider.api,
        presetId: 'gemini',
        baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
      );
      final ok = _MockBrainTransport()..respondWith({'actions': []});
      final connected = await OpenAiBrainClient(
        config: config,
        apiKey: 'k',
        transport: ok,
      ).testConnection();
      expect(connected, contains('Brain connected'));
      expect(connected, contains('gemini-3.5-flash-lite'));
      // Tiny request, default model sent.
      expect(ok.requests.single.body, contains('gemini-3.5-flash-lite'));
      final badKey = _MockBrainTransport()..respondRaw(401, '{}');
      expect(
        await OpenAiBrainClient(
          config: config,
          apiKey: 'k',
          transport: badKey,
        ).testConnection(),
        contains('rejected your API key'),
      );
      final badModel = _MockBrainTransport()..respondRaw(404, '{}');
      expect(
        await OpenAiBrainClient(
          config: config,
          apiKey: 'k',
          transport: badModel,
        ).testConnection(),
        contains('could not find model'),
      );
      expect(
        await OpenAiBrainClient(config: config, apiKey: null).testConnection(),
        contains('Paste your API key first'),
      );
    });

    test('key store round-trip, masked by design', () async {
      final store = MemoryBrainKeyStore();
      expect(await store.hasKey(), isFalse);
      await store.writeKey('  sk-test  ');
      expect(await store.hasKey(), isTrue);
      expect(await store.readKey(), 'sk-test');
      await store.deleteKey();
      expect(await store.hasKey(), isFalse);
    });
  });

  group('mock brain end to end', () {
    late _FakeHost host;
    late _MockBrainTransport transport;
    late MemoryBrainKeyStore keyStore;
    late BrainService brain;
    late _FakeEngine engine;
    late _FakeTts tts;
    late VoiceCommandService voice;

    BrainService makeBrain({bool configured = true}) {
      final service = BrainService(
        host: host,
        configProvider: () => configured
            ? const BrainConfig(
                provider: BrainProvider.api,
                presetId: 'openai',
                baseUrl: 'https://api.openai.com/v1',
                model: 'mock-model',
              )
            : const BrainConfig(),
        keyStore: keyStore,
        transport: transport,
        now: () => DateTime(2026, 12, 15, 6, 4), // Tuesday
      );
      service.enabled = true;
      return service;
    }

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      host = _FakeHost();
      transport = _MockBrainTransport();
      keyStore = MemoryBrainKeyStore();
      await keyStore.writeKey('sk-mock-key');
      brain = makeBrain();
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

    test(
      '(a) valid multi-step plan: readback, confirm, executes, logged',
      () async {
        transport.respondWith({
          'actions': [
            {'action': 'save_camera', 'camera': 'CICERO AND I55'},
            {'action': 'set_digest_time', 'hour': 6, 'minute': 30},
            {'action': 'watch_area', 'camera': 'COLUMBUS AND ILLINOIS'},
          ],
        });
        await voice.execute(
          const VoiceCommand(
            VoiceCommandKind.brainRequest,
            brainRequest: 'plan my morning',
            rawText: 'plan my morning',
          ),
        );
        // Handoff first, then the readback; nothing executed yet.
        expect(tts.spoken.first, 'Let me think about that.');
        expect(tts.spoken.last, contains('Plan: 3 steps'));
        expect(tts.spoken.last, contains('save CICERO AND I55'));
        expect(tts.spoken.last, contains('Say yes to do it'));
        expect(voice.phase, VoicePhase.confirming);
        expect(host.saved().map((s) => s.cameraId), ['1']);
        expect(host.digestHour, 7);

        engine.emit(const VoiceFinal('yes'));
        await pumpEventQueue();
        expect(host.saved().map((s) => s.cameraId), containsAll(['1', '2']));
        expect(host.digestHour, 6);
        expect(host.digestMinute, 30);
        expect(
          host.watchAreas().map((a) => a.name),
          contains('COLUMBUS AND ILLINOIS'),
        );
        expect(tts.spoken.last, contains('Saved CICERO AND I55'));
        final log = await brain.executor.log.entries();
        expect(log.length, 3);
        expect(log.map((e) => e.actionWire), [
          'save_camera',
          'set_digest_time',
          'watch_area',
        ]);
      },
    );

    test(
      '(b) invalid steps: repair re-ask once, then executes repaired',
      () async {
        transport
          ..respondWith({
            'actions': [
              {'action': 'save_camera', 'camera': 'MADISON AND WACKER'},
              {'action': 'set_digest_time', 'hour': 25, 'timezone': 'Chicago'},
              {'action': 'save_camera', 'camera': 'CICERO AND I55'},
            ],
          })
          ..respondWith({
            'actions': [
              {'action': 'save_camera', 'camera': 'CICERO AND I55'},
              {'action': 'set_digest_time', 'hour': 6, 'minute': 30},
            ],
          });
        await voice.execute(
          const VoiceCommand(
            VoiceCommandKind.brainRequest,
            brainRequest: 'plan my morning',
            rawText: 'plan my morning',
          ),
        );
        expect(transport.requests.length, 2);
        // The repair request names the problems.
        final repairBody = transport.requests[1].body;
        expect(repairBody, contains('cannot run'));
        expect(repairBody, contains('MADISON'));
        expect(repairBody, contains('invented field'));
        // Repaired plan read back clean.
        expect(tts.spoken.last, contains('Plan: 2 steps'));
        expect(tts.spoken.last, isNot(contains('dropped')));
        engine.emit(const VoiceFinal('yes'));
        await pumpEventQueue();
        expect(host.digestHour, 6);
        expect(host.saved().map((s) => s.cameraId), contains('2'));
      },
    );

    test(
      '(b2) still invalid after repair: dropped reported in readback',
      () async {
        transport
          ..respondWith({
            'actions': [
              {'action': 'save_camera', 'camera': 'MADISON AND WACKER'},
              {'action': 'save_camera', 'camera': 'CICERO AND I55'},
            ],
          })
          ..respondWith({
            'actions': [
              {'action': 'save_camera', 'camera': 'MADISON AND WACKER'},
              {'action': 'save_camera', 'camera': 'CICERO AND I55'},
            ],
          });
        await voice.execute(
          const VoiceCommand(
            VoiceCommandKind.brainRequest,
            brainRequest: 'plan my morning',
            rawText: 'plan my morning',
          ),
        );
        expect(transport.requests.length, 2); // exactly one repair
        expect(tts.spoken.last, contains('I dropped 1 step'));
        expect(tts.spoken.last, contains('MADISON'));
        expect(tts.spoken.last, contains('Plan: 1 step'));
        engine.emit(const VoiceFinal('yes'));
        await pumpEventQueue();
        expect(host.saved().map((s) => s.cameraId), containsAll(['1', '2']));
      },
    );

    test('(c) confirmation refusal executes nothing', () async {
      transport.respondWith({
        'actions': [
          {'action': 'save_camera', 'camera': 'CICERO AND I55'},
          {'action': 'set_digest_time', 'hour': 6, 'minute': 30},
        ],
      });
      await voice.execute(
        const VoiceCommand(
          VoiceCommandKind.brainRequest,
          brainRequest: 'plan my morning',
          rawText: 'plan my morning',
        ),
      );
      engine.emit(const VoiceFinal('no'));
      await pumpEventQueue();
      expect(tts.spoken.last, contains('cancelled'));
      expect(host.saved().map((s) => s.cameraId), ['1']);
      expect(host.digestHour, 7);
      expect(await brain.executor.log.entries(), isEmpty);
    });

    test('(d) undo restores prior state and walks back the plan', () async {
      transport.respondWith({
        'actions': [
          {'action': 'save_camera', 'camera': 'CICERO AND I55'},
          {'action': 'set_digest_time', 'hour': 6, 'minute': 30},
        ],
      });
      await voice.execute(
        const VoiceCommand(
          VoiceCommandKind.brainRequest,
          brainRequest: 'plan my morning',
          rawText: 'plan my morning',
        ),
      );
      engine.emit(const VoiceFinal('yes'));
      await pumpEventQueue();
      expect(host.digestHour, 6);

      // Deterministic undo, no brain call.
      final callsBefore = transport.requests.length;
      await voice.execute(
        const VoiceCommand(VoiceCommandKind.undoThat, rawText: 'undo that'),
      );
      expect(transport.requests.length, callsBefore);
      expect(host.digestHour, 7);
      expect(host.digestMinute, 0);
      expect(tts.spoken.last, contains('Digest time is back to'));
      expect(tts.spoken.last, contains('undo that again'));

      await voice.execute(
        const VoiceCommand(VoiceCommandKind.undoThat, rawText: 'undo that'),
      );
      expect(host.saved().map((s) => s.cameraId), ['1']);
      expect(tts.spoken.last, contains('Removed it from your saved'));

      await voice.execute(
        const VoiceCommand(VoiceCommandKind.undoThat, rawText: 'undo that'),
      );
      expect(tts.spoken.last, 'Nothing to undo.');
    });

    test('(d2) read-only action undo is honest', () async {
      transport.respondWith({
        'actions': [
          {'action': 'explain_risk', 'camera': 'STATE AND 79TH'},
        ],
      });
      await voice.execute(
        const VoiceCommand(
          VoiceCommandKind.brainRequest,
          brainRequest: 'why is state and 79th high',
          rawText: 'why is state and 79th high',
        ),
      );
      // Read-only: immediate factor-based answer, no confirmation.
      expect(voice.phase, VoicePhase.idle);
      expect(tts.spoken.last, contains('high risk today'));
      expect(tts.spoken.last, contains('averaged 26.7'));
      await voice.execute(
        const VoiceCommand(VoiceCommandKind.undoThat, rawText: 'undo that'),
      );
      expect(tts.spoken.last, contains('cannot be undone'));
      expect(tts.spoken.last, contains('read-only'));
    });

    test('(e) brain timeout fails plainly', () async {
      transport.failWith(TimeoutException('slow'));
      await voice.execute(
        const VoiceCommand(
          VoiceCommandKind.brainRequest,
          brainRequest: 'plan my morning',
          rawText: 'plan my morning',
        ),
      );
      expect(tts.spoken.last, kBrainTimeoutText);
      expect(host.saved().map((s) => s.cameraId), ['1']);
    });

    test(
      '(e2) unconfigured brain: plain guidance, no silent failure',
      () async {
        final unconfigured = makeBrain(configured: false);
        final voice2 = VoiceCommandService(
          engine: _FakeEngine(),
          tts: tts,
          data: _FakeData(host),
          enabled: true,
          brain: unconfigured,
        );
        addTearDown(voice2.dispose);
        await voice2.execute(
          const VoiceCommand(
            VoiceCommandKind.brainRequest,
            brainRequest: 'plan my morning',
            rawText: 'plan my morning',
          ),
        );
        expect(tts.spoken.last, kBrainUnconfiguredText);
        expect(transport.requests, isEmpty);
        // Unknown speech keeps the old guidance when no brain.
        await voice2.execute(
          const VoiceCommand(VoiceCommandKind.unknown, rawText: 'play music'),
        );
        expect(tts.spoken.last, kVoiceUnknownText);
      },
    );

    test('(f) deterministic commands never wake the brain', () async {
      await voice.execute(
        const VoiceCommand(
          VoiceCommandKind.nearestCamera,
          rawText: 'nearest camera',
        ),
      );
      expect(tts.spoken.last, contains('STATE AND 79TH'));
      expect(transport.requests, isEmpty);
    });

    test(
      'unknown speech falls back to brain with handoff when configured',
      () async {
        transport.respondWith({
          'actions': [
            {'action': 'read_digest'},
          ],
        });
        await voice.execute(
          const VoiceCommand(
            VoiceCommandKind.unknown,
            rawText: 'how is my morning looking tomorrow',
          ),
        );
        expect(tts.spoken.first, 'Let me think about that.');
        expect(tts.spoken.last, contains('Your digest'));
        expect(transport.requests.length, 1);
      },
    );

    test('set_alert schedules one-off and undo cancels it', () async {
      transport.respondWith({
        'actions': [
          {
            'action': 'set_alert',
            'camera': 'STATE AND 79TH',
            'hour': 7,
            'minute': 15,
            'day': 'tomorrow',
          },
        ],
      });
      await voice.execute(
        const VoiceCommand(
          VoiceCommandKind.brainRequest,
          brainRequest: 'alert me about state and 79th tomorrow',
          rawText: 'alert me about state and 79th tomorrow',
        ),
      );
      engine.emit(const VoiceFinal('yes'));
      await pumpEventQueue();
      expect(host.scheduledAlerts.length, 1);
      expect(host.scheduledAlerts.single.when, DateTime(2026, 12, 16, 7, 15));
      await voice.execute(
        const VoiceCommand(VoiceCommandKind.undoThat, rawText: 'undo that'),
      );
      expect(host.cancelledAlerts, [host.scheduledAlerts.single.id]);
      expect(tts.spoken.last, contains('alert is cancelled'));
    });

    test('watch then stop_watch, undo re-adds the area', () async {
      transport.respondWith({
        'actions': [
          {'action': 'stop_watch', 'area': 'COLUMBUS AND ILLINOIS'},
        ],
      });
      host.areas.add(
        WatchArea(
          id: 'a1',
          name: 'COLUMBUS AND ILLINOIS',
          latitude: 41.891,
          longitude: -87.620,
          radiusM: 500,
        ),
      );
      await voice.execute(
        const VoiceCommand(
          VoiceCommandKind.brainRequest,
          brainRequest: 'stop watching columbus and illinois',
          rawText: 'stop watching columbus and illinois',
        ),
      );
      engine.emit(const VoiceFinal('yes'));
      await pumpEventQueue();
      expect(host.watchAreas(), isEmpty);
      await voice.execute(
        const VoiceCommand(VoiceCommandKind.undoThat, rawText: 'undo that'),
      );
      expect(host.watchAreas().single.name, 'COLUMBUS AND ILLINOIS');
      expect(host.watchAreas().single.radiusM, 500);
    });

    test(
      'privacy: only request, times, names leave; key only in header',
      () async {
        transport.respondWith({
          'actions': [
            {'action': 'read_digest'},
          ],
        });
        await voice.execute(
          const VoiceCommand(
            VoiceCommandKind.brainRequest,
            brainRequest: 'plan my morning around state and 79th',
            rawText: 'plan my morning around state and 79th',
          ),
        );
        final request = transport.requests.single;
        expect(
          request.uri.toString(),
          'https://api.openai.com/v1/chat/completions',
        );
        expect(request.headers['Authorization'], 'Bearer sk-mock-key');
        final body = request.body;
        expect(body, contains('STATE AND 79TH')); // candidate/saved name
        expect(body, contains('Digest time'));
        expect(body, isNot(contains('sk-mock-key')));
        expect(body, isNot(contains('41.751'))); // no GPS
        expect(body, isNot(contains('-87.624')));
        expect(body.toLowerCase(), isNot(contains('latitude')));
        expect(body.toLowerCase(), isNot(contains('longitude')));
        // 'on_device' is a brain_provider setting value in the
        // vocabulary, not identity: ban device id/name fields.
        expect(body.toLowerCase(), isNot(contains('device_id')));
        expect(body.toLowerCase(), isNot(contains('device_name')));
        expect(body.toLowerCase(), isNot(contains('"device"')));
      },
    );

    test('barge-in tap during brain thinking cancels the request', () async {
      final gate = Completer<void>();
      transport.gate = gate;
      transport.respondWith({
        'actions': [
          {'action': 'save_camera', 'camera': 'CICERO AND I55'},
        ],
      });
      final running = voice.execute(
        const VoiceCommand(
          VoiceCommandKind.brainRequest,
          brainRequest: 'plan my morning',
          rawText: 'plan my morning',
        ),
      );
      await pumpEventQueue();
      expect(voice.phase, VoicePhase.thinking);
      await voice.tapToTalk();
      expect(tts.spoken.last, 'Cancelled.');
      gate.complete();
      await running;
      await pumpEventQueue();
      // Late answer dropped: no readback, no execution.
      expect(tts.spoken.any((s) => s.contains('Plan:')), isFalse);
      expect(host.saved().map((s) => s.cameraId), ['1']);
    });

    test('provider HTTP error speaks plainly, key never echoed', () async {
      transport.respondRaw(401, '{"error": "bad key sk-mock-key"}');
      await voice.execute(
        const VoiceCommand(
          VoiceCommandKind.brainRequest,
          brainRequest: 'plan my morning',
          rawText: 'plan my morning',
        ),
      );
      expect(tts.spoken.last, contains('rejected your API key'));
      expect(tts.spoken.last, isNot(contains('sk-mock-key')));
    });

    test('empty plan from brain gets plain refusal', () async {
      transport
        ..respondWith({'actions': []})
        ..respondWith({'actions': []});
      await voice.execute(
        const VoiceCommand(
          VoiceCommandKind.brainRequest,
          brainRequest: 'plan a trip to the moon',
          rawText: 'plan a trip to the moon',
        ),
      );
      expect(tts.spoken.last, contains('could not turn that into a safe'));
      expect(host.saved().map((s) => s.cameraId), ['1']);
    });
  });

  testWidgets('Settings shows brain section locked for free tier', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(800, 12000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = RedunatorApiClient(
      baseUrl: 'http://10.0.2.2:8000',
      httpClient: MockClient((req) async => http.Response('{}', 200)),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsScreen(
            settings: AppSettings.withValues(),
            client: client,
            proximity: ProximityService(),
            sound: SoundService(),
            subscription: SubscriptionService(),
            backgroundAlerts: BackgroundAlertsService(),
            digest: MorningDigestService(),
            saved: SavedService(),
            areaWatch: AreaWatchService(),
            spoken: SpokenAlertService(),
            voice: VoiceCommandService.inert(),
            brainKeyStore: MemoryBrainKeyStore(),
            widgetService: WidgetService(),
            onSettingsChanged: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Brain (AI planner)'), findsOneWidget);
    expect(find.textContaining('optional AI brain'), findsOneWidget);
  });

  testWidgets('key-only brain setup: key + Test brain, Advanced collapsed', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(800, 12000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = RedunatorApiClient(
      baseUrl: 'http://10.0.2.2:8000',
      httpClient: MockClient((req) async => http.Response('{}', 200)),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsScreen(
            settings: AppSettings.withValues(
              brainProvider: BrainProvider.api,
              brainPresetId: 'gemini',
              brainBaseUrl:
                  'https://generativelanguage.googleapis.com/v1beta/openai',
              brainModel: 'gemini-3.5-flash-lite',
            ),
            client: client,
            proximity: ProximityService(),
            sound: SoundService(),
            subscription: _ExclusiveSubscription(),
            backgroundAlerts: BackgroundAlertsService(),
            digest: MorningDigestService(),
            saved: SavedService(),
            areaWatch: AreaWatchService(),
            spoken: SpokenAlertService(),
            voice: VoiceCommandService.inert(),
            brainKeyStore: MemoryBrainKeyStore(),
            widgetService: WidgetService(),
            onSettingsChanged: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Your API key'), findsOneWidget);
    expect(find.text('Test brain'), findsOneWidget);
    expect(find.text('Save'), findsOneWidget);
    expect(find.text('Advanced'), findsOneWidget);
    // Base URL / Model live under collapsed Advanced.
    expect(find.text('Base URL (OpenAI-compatible)'), findsNothing);
    expect(find.textContaining('gemini-3.5-flash-lite'), findsWidgets);
  });

  testWidgets('Test on-device brain speaks immediately and shows Testing…', (
    tester,
  ) async {
    // Regression 2026-12-16: the tap produced no speech and
    // no label change while 20 requests ran silently.
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(800, 12000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = localBrainModelById(kRecommendedLocalBrainModelId);
    final tts = _RecordingTts();
    final engine = _GatedEngine();
    final client = RedunatorApiClient(
      baseUrl: 'http://10.0.2.2:8000',
      httpClient: MockClient((req) async => http.Response('{}', 200)),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsScreen(
            settings: AppSettings.withValues(
              brainProvider: BrainProvider.onDevice,
              brainLocalModelId: model.id,
            ),
            client: client,
            proximity: ProximityService(),
            sound: SoundService(),
            subscription: _ExclusiveSubscription(),
            backgroundAlerts: BackgroundAlertsService(),
            digest: MorningDigestService(),
            saved: SavedService(),
            areaWatch: AreaWatchService(),
            spoken: SpokenAlertService(engine: tts),
            voice: VoiceCommandService.inert(),
            brainKeyStore: MemoryBrainKeyStore(),
            localModelStore: _ReadyStore(),
            localEngine: engine,
            widgetService: WidgetService(),
            onSettingsChanged: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('Test on-device brain'), findsOneWidget);

    await tester.tap(find.text('Test on-device brain'));
    await tester.pump();
    await tester.pump();
    // Button shows Testing… (and is disabled) while the
    // quick request is still in flight, and speech started.
    expect(find.text('Testing on-device brain…'), findsOneWidget);
    expect(tts.spoken.first, contains('Testing the on-device brain'));
    expect(tts.spoken.first, contains('SmolLM2 360M tuned'));

    // Quick request fails plainly; full eval never starts.
    engine.fail(
      const BrainException(
        BrainErrorKind.unreachable,
        'The on-device brain could not run on this phone.',
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('Test on-device brain'), findsOneWidget);
    expect(tts.spoken.last, contains('Quick test failed'));
    expect(tts.spoken.last, contains('could not run on this phone'));
    expect(engine.calls, 1);
  });
}

/// Store that reports ready without touching disk, so the
/// widget test stays in fake-async (no real IO, no runAsync).
class _ReadyStore extends LocalModelStore {
  @override
  Future<bool> isReady(LocalBrainModel model) async => true;
  @override
  Future<File> modelFile(LocalBrainModel model) async =>
      File('/tmp/${model.fileName}');
}

class _RecordingTts implements TtsEngine {
  final List<String> spoken = [];
  @override
  Future<void> speak(String text) async => spoken.add(text);
  @override
  Future<void> stop() async {}
}

/// Engine whose first generate() waits for the test to fail it.
class _GatedEngine implements LocalInferenceEngine {
  final Completer<String> _gate = Completer<String>();
  int calls = 0;
  void fail(Object error) => _gate.completeError(error);
  @override
  void cancel() {}
  @override
  LocalGenerationTiming? get lastTiming => null;
  @override
  Future<String> generate({
    required LocalBrainModel model,
    required String modelPath,
    required String systemPrompt,
    required String userPrompt,
    required Duration timeout,
    LocalEngineOptions options = const LocalEngineOptions(),
  }) {
    calls++;
    return _gate.future;
  }
}

class _ExclusiveSubscription extends SubscriptionService {
  @override
  SubscriptionTier get tier => SubscriptionTier.exclusive;
}

/// Mock brain transport: queued OpenAI-shaped replies, records
/// every request for privacy/repair assertions.
class _MockBrainTransport implements BrainTransport {
  final List<({Uri uri, Map<String, String> headers, String body})> requests =
      [];
  final List<({int statusCode, String body})> _responses = [];
  Object? _error;
  Completer<void>? gate;

  void respondWith(Map<String, dynamic> plan) {
    _responses.add((
      statusCode: 200,
      body: jsonEncode({
        'choices': [
          {
            'message': {'content': jsonEncode(plan)},
          },
        ],
      }),
    ));
  }

  void respondRaw(int statusCode, String body) =>
      _responses.add((statusCode: statusCode, body: body));

  void failWith(Object error) => _error = error;

  @override
  Future<({int statusCode, String body})> postJson(
    Uri uri, {
    required Map<String, String> headers,
    required String body,
    required Duration timeout,
  }) async {
    requests.add((uri: uri, headers: headers, body: body));
    if (gate != null) await gate!.future;
    if (_error != null) throw _error!;
    if (_responses.isEmpty) {
      return (
        statusCode: 200,
        body: '{"choices":[{"message":{"content":"{\\"actions\\":[]}"}}]}',
      );
    }
    return _responses.removeAt(0);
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
  final List<WatchArea> areas = [];
  final List<({int id, String cameraName, DateTime when})> scheduledAlerts = [];
  final List<int> cancelledAlerts = [];
  int digestHour = 7;
  int digestMinute = 0;
  bool ticketOpened = false;
  int _nextAlertId = 4001;
  int _nextAreaId = 1;

  @override
  Future<List<Intersection>> cameras() async => _cameras;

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
    reasons: const [
      'This camera averaged 26.7 violations/day before the test window (baseline level).',
      '7-day rolling average is 24.1 violations/day.',
    ],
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
  List<SavedIntersection> saved() => List.unmodifiable(savedList);

  @override
  Future<void> saveCamera(Intersection camera) async {
    if (savedList.any((s) => s.cameraId == camera.cameraId)) return;
    savedList.add(
      SavedIntersection(
        cameraId: camera.cameraId,
        intersection: camera.intersection,
        latitude: camera.latitude,
        longitude: camera.longitude,
      ),
    );
  }

  @override
  Future<void> removeSavedCamera(String cameraId) async =>
      savedList.removeWhere((s) => s.cameraId == cameraId);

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
  }) async {
    final area = WatchArea(
      id: 'area-${_nextAreaId++}',
      name: name,
      latitude: latitude,
      longitude: longitude,
      radiusM: radiusM,
    );
    areas.add(area);
    return area;
  }

  @override
  Future<void> removeWatchArea(String id) async =>
      areas.removeWhere((a) => a.id == id);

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

  final List<({int id, String destinationName, DateTime when})>
  departureAlerts = [];

  @override
  Future<DepartureFactors> departureFactors(Intersection camera) async =>
      const DepartureFactors();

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
  Future<String> digestText() async => 'Your digest. STATE AND 79TH high.';

  @override
  void openTicketReport() => ticketOpened = true;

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
  int commandStarts = 0;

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
