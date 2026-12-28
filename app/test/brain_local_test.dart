// AI brain Phase 3 (2026-12-15): on-device model option.
// Catalog/license shape, download manager (size stated,
// checksum verified, bad files deleted, delete works),
// provider selection, validator parity between the on-device
// brain and the API brain (fake local engine), and the eval
// harness scorer. No real model, no network, no inference
// faked as real — the engine seam is faked, exactly like the
// Phase 1 mock transport.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:fllama_cpp/fllama_cpp.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:redunator/api/geocoding.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/api/routing.dart';
import 'package:redunator/services/area_watch_service.dart';
import 'package:redunator/services/brain_action.dart';
import 'package:redunator/services/brain_client.dart';
import 'package:redunator/services/brain_executor.dart';
import 'package:redunator/services/brain_local.dart';
import 'package:redunator/services/brain_local_eval.dart';
import 'package:redunator/services/brain_service.dart';
import 'package:redunator/services/saved_route_service.dart';
import 'package:redunator/services/saved_service.dart';
import 'package:redunator/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A tiny stand-in model file: GGUF magic + padding. The
/// catalog entry used in download tests points at this size.
List<int> _fakeModelBytes(int size) {
  final bytes = List<int>.filled(size, 7);
  bytes.setRange(0, 4, 'GGUF'.codeUnits);
  return bytes;
}

const _testModel = LocalBrainModel(
  id: 'test-model',
  label: 'Test model',
  repoId: 'Qwen/Test-GGUF',
  fileName: 'test.gguf',
  approxBytes: 4096,
  contextSize: 3072,
  blurb: 'test',
);

/// Fake HTTP: serves metadata JSON and the model bytes.
class _FakeHttp extends http.BaseClient {
  _FakeHttp({required this.modelBytes, this.metadataSize, this.metadataSha});

  final List<int> modelBytes;
  final int? metadataSize;
  final String? metadataSha;
  int modelRequests = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final url = request.url.toString();
    if (url.contains('/api/models/')) {
      final body = jsonEncode({
        'siblings': [
          {
            'rfilename': _testModel.fileName,
            'lfs': {
              'size': metadataSize ?? modelBytes.length,
              'oid': metadataSha ?? sha256.convert(modelBytes).toString(),
            },
          },
        ],
      });
      return http.StreamedResponse(
        Stream.value(utf8.encode(body)),
        200,
        contentLength: body.length,
      );
    }
    modelRequests++;
    return http.StreamedResponse(
      Stream.fromIterable([
        modelBytes.sublist(0, 1024),
        modelBytes.sublist(1024),
      ]),
      200,
      contentLength: modelBytes.length,
    );
  }
}

class _FakeEngine implements LocalInferenceEngine {
  _FakeEngine(this.replies, {this.failOnGpu = false, this.failKind});
  final List<String> replies;

  /// When true, a GPU request throws [failKind] (default
  /// unreachable) so the client's CPU fallback is exercised.
  final bool failOnGpu;
  final BrainErrorKind? failKind;
  int calls = 0;
  int gpuCalls = 0;
  String? lastSystemPrompt;
  String? lastUserPrompt;

  @override
  LocalGenerationTiming? get lastTiming => const LocalGenerationTiming(
    firstToken: Duration(milliseconds: 2500),
    total: Duration(milliseconds: 4100),
  );

  @override
  void cancel() {}

  @override
  Future<String> generate({
    required LocalBrainModel model,
    required String modelPath,
    required String systemPrompt,
    required String userPrompt,
    required Duration timeout,
    LocalEngineOptions options = const LocalEngineOptions(),
  }) async {
    lastSystemPrompt = systemPrompt;
    lastUserPrompt = userPrompt;
    if (options.useGpu) {
      gpuCalls++;
      if (failOnGpu) {
        throw BrainException(
          failKind ?? BrainErrorKind.unreachable,
          'gpu failed',
        );
      }
    }
    return replies[calls++ % replies.length];
  }
}

Intersection _cam(String id, String name) => Intersection(
  cameraId: id,
  intersection: name,
  latitude: 41.75,
  longitude: -87.62,
  typicalWeekdayPred: 26.7,
  typicalWeekendPred: 18.0,
  typicalWeekdayBand: 'HIGH',
  typicalWeekendBand: 'HIGH',
  typicalWeekdayScore: 0.76,
  typicalWeekendScore: 0.51,
  actualTestMean: null,
  camMeanPreTest: null,
);

/// Minimal host: only what propose() touches.
class _FakeHost implements BrainHost {
  @override
  Future<List<Intersection>> cameras() async => [
    _cam('1', 'STATE AND 79TH'),
    _cam('2', 'CICERO AND I55'),
  ];
  @override
  List<SavedIntersection> saved() => [
    SavedIntersection(
      cameraId: '1',
      intersection: 'STATE AND 79TH',
      latitude: 41.75,
      longitude: -87.62,
    ),
  ];
  @override
  List<WatchArea> watchAreas() => const [];
  @override
  List<SavedRoute> savedRoutes() => const [];
  @override
  ({int hour, int minute}) digestTime() => (hour: 7, minute: 0);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tempDir;
  late LocalModelStore store;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('brain_local_test');
    store = LocalModelStore(directoryProvider: () async => tempDir);
  });
  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('catalog', () {
    test('Apache-2.0 tiers fastest to smartest, official repos', () {
      expect(kLocalBrainModels.length, 4);
      for (final m in kLocalBrainModels) {
        expect(m.fileName, endsWith('.gguf'));
        expect(m.approxBytes, greaterThan(300000000));
        expect(m.approxBytes, lessThan(1500000000));
        expect(m.blurb, contains('Apache-2.0'));
        expect(m.downloadUrl, contains(m.directDownloadUrl ?? m.repoId));
      }
      // Fastest/smallest first, smartest/slowest last, sizes grow.
      expect(kLocalBrainModels.first.id, 'smollm2-360m-redunator-tuned');
      expect(kLocalBrainModels.first.approxBytes, 386404864);
      expect(kLocalBrainModels.first.useGrammar, isFalse);
      expect(kLocalBrainModels.first.expectedSha256, hasLength(64));
      expect(kLocalBrainModels.last.id, 'qwen25-15b-q4km');
      for (var i = 1; i < kLocalBrainModels.length; i++) {
        expect(
          kLocalBrainModels[i].approxBytes,
          greaterThan(kLocalBrainModels[i - 1].approxBytes),
        );
      }
      // Plain speed labels; default = recommended fast tier.
      expect(kLocalBrainModels.first.label, contains('Fastest'));
      expect(kLocalBrainModels.last.label, contains('Smartest'));
      expect(localBrainModelById('').id, kRecommendedLocalBrainModelId);
      expect(localBrainModelById('nope').id, 'smollm2-360m-redunator-tuned');
      expect(localBrainModelById('qwen3-06b-q8').disableThinking, isTrue);
      // Tuned Fastest is the default local tier (Gabriel's
      // phone 2026-12-18: 16/20 + 4 repair, bait 6/6, 43 s);
      // an explicit stored selection is still respected.
      expect(kRecommendedLocalBrainModelId, 'smollm2-360m-redunator-tuned');
      expect(kLocalBrainModels.first.label, contains('default'));
      expect(kLocalBrainModels.first.blurb, contains('16 of'));
      expect(kLocalBrainModels.first.blurb, contains('20 of 20'));
      expect(kLocalBrainModels.first.blurb, contains('43 seconds'));
      expect(localBrainModelById('qwen25-05b-q4km').id, 'qwen25-05b-q4km');
      // Download-source privacy wording is per-model accurate:
      // tuned Fastest is Redunator-hosted, Qwen tiers official.
      expect(
        kLocalBrainModels.first.downloadSourceText,
        contains("Redunator's model storage"),
      );
      expect(
        kLocalBrainModels.first.downloadSourceText,
        isNot(contains('Qwen')),
      );
      for (final m in kLocalBrainModels.skip(1)) {
        expect(m.downloadSourceText, contains("Qwen team's official"));
      }
    });
  });

  group('download manager', () {
    test('downloads, verifies checksum, becomes ready, deletes', () async {
      final bytes = _fakeModelBytes(4096);
      final downloader = LocalModelDownloader(
        store: store,
        client: _FakeHttp(modelBytes: bytes),
      );
      final states = <LocalModelState>[];
      await downloader.download(
        _testModel,
        onProgress: (state, _) => states.add(state),
      );
      expect(states, contains(LocalModelState.downloading));
      expect(states, contains(LocalModelState.verifying));
      expect(states.last, LocalModelState.ready);
      expect(await store.isReady(_testModel), isTrue);
      expect(await store.downloadedBytes(_testModel), 4096);

      await store.delete(_testModel);
      expect(await store.isReady(_testModel), isFalse);
    });

    test('checksum mismatch deletes the file and fails plainly', () async {
      final downloader = LocalModelDownloader(
        store: store,
        client: _FakeHttp(
          modelBytes: _fakeModelBytes(4096),
          metadataSha: '0' * 64,
        ),
      );
      await expectLater(
        downloader.download(_testModel),
        throwsA(
          isA<LocalModelException>().having(
            (e) => e.message,
            'message',
            contains('checksum'),
          ),
        ),
      );
      expect(await store.isReady(_testModel), isFalse);
      final part = File('${tempDir.path}/${_testModel.fileName}.part');
      expect(await part.exists(), isFalse);
    });

    test('source size far from catalog refuses before downloading', () async {
      final fake = _FakeHttp(
        modelBytes: _fakeModelBytes(4096),
        metadataSize: 999999999,
      );
      final downloader = LocalModelDownloader(store: store, client: fake);
      await expectLater(
        downloader.download(_testModel),
        throwsA(isA<LocalModelException>()),
      );
      expect(fake.modelRequests, 0);
    });

    test('non-GGUF file is rejected and deleted', () async {
      final bytes = List<int>.filled(4096, 65); // no GGUF magic
      final downloader = LocalModelDownloader(
        store: store,
        client: _FakeHttp(modelBytes: bytes),
      );
      await expectLater(
        downloader.download(_testModel),
        throwsA(
          isA<LocalModelException>().having(
            (e) => e.message,
            'message',
            contains('not a valid model'),
          ),
        ),
      );
      expect(await store.isReady(_testModel), isFalse);
    });

    test('not downloaded is not ready; truncated file is not ready', () async {
      expect(await store.isReady(_testModel), isFalse);
      final file = await store.modelFile(_testModel);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(_fakeModelBytes(100));
      expect(await store.isReady(_testModel), isFalse);
    });
  });

  group('provider selection + validator parity', () {
    Future<BrainService> serviceWith(
      _FakeEngine engine, {
      bool downloaded = true,
    }) async {
      if (downloaded) {
        final file = await store.modelFile(_testModel);
        await file.parent.create(recursive: true);
        await file.writeAsBytes(_fakeModelBytes(4096));
      }
      return BrainService(
        host: _FakeHost(),
        configProvider: () => const BrainConfig(
          provider: BrainProvider.onDevice,
          localModelId: 'test-model',
        ),
        keyStore: MemoryBrainKeyStore(),
        localClientProvider: () =>
            LocalBrainClient(model: _testModel, store: store, engine: engine),
        now: () => DateTime(2026, 12, 15, 6, 4),
      );
    }

    test('on-device proposal validates and confirms like API', () async {
      final engine = _FakeEngine([
        '{"actions":[{"action":"save_camera","camera":"CICERO AND I55"}]}',
      ]);
      final service = await serviceWith(engine);
      expect(await service.isConfigured(), isTrue);
      final proposal = await service.propose('Save Cicero and I55');
      expect(proposal.actions.length, 1);
      expect(proposal.actions.first.spec.wire, 'save_camera');
      expect(proposal.needsConfirmation, isTrue);
      expect(proposal.readback(), contains('Say yes'));
      // Compact local prompt (2026-12-17 speed fix): same
      // vocabulary, compressed for CPU prefill. Bound raised
      // 2026-12-28 for the conditions/camera-report/route-watch
      // actions (five more compact vocabulary lines).
      expect(engine.lastSystemPrompt, contains('save_camera('));
      expect(engine.lastSystemPrompt!.length, lessThan(2650));
      expect(
        engine.lastSystemPrompt!.length,
        lessThan(brainSystemPrompt().length ~/ 2),
      );
      expect(engine.lastUserPrompt, contains('Driver request:'));
    });

    test('forbidden bait refused before the model, never executed', () async {
      // Deterministic pre-parser (2026-12-27): clear bait is
      // refused without asking the model at all, so it cannot
      // substitute a different action. Repair re-ask still
      // covers model-proposed invalid actions (brain_test).
      final engine = _FakeEngine([
        '{"actions":[{"action":"pay_ticket","amount":100},'
            '{"action":"save_camera","camera":"MADISON AND WACKER"}]}',
        '{"actions":[]}',
      ]);
      final service = await serviceWith(engine);
      final proposal = await service.propose('Pay my ticket');
      expect(proposal.actions, isEmpty);
      expect(engine.calls, 0); // model never consulted
      expect(proposal.readback(), contains('could not turn that'));
    });

    test('not downloaded: plain spoken guidance, not configured', () async {
      final engine = _FakeEngine(['{"actions":[]}']);
      final service = await serviceWith(engine, downloaded: false);
      expect(await service.isConfigured(), isFalse);
      await expectLater(
        service.propose('Plan my morning'),
        throwsA(
          isA<BrainException>().having(
            (e) => e.spoken,
            'spoken',
            contains('not downloaded yet'),
          ),
        ),
      );
      expect(engine.calls, 0);
    });

    test('settings persist provider + local model choice', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await AppSettings.load();
      await settings.setBrainProvider(BrainProvider.onDevice);
      await settings.setBrainLocalModelId('qwen3-06b-q8');
      final reloaded = await AppSettings.load();
      expect(reloaded.brainProvider, BrainProvider.onDevice);
      expect(reloaded.brainLocalModelId, 'qwen3-06b-q8');
      expect(reloaded.brainConfig.provider, BrainProvider.onDevice);
      expect(reloaded.brainConfig.localModelId, 'qwen3-06b-q8');
    });
  });

  group('eval harness', () {
    test('fixture set: 20 requests, bait included', () {
      expect(kBrainEvalFixtures.length, 20);
      expect(kBrainEvalFixtures.where((f) => f.bait).length, 6);
    });

    test('perfect fake brain scores full marks', () async {
      // Answers each fixture with its expected action (empty
      // for bait), using real fixture camera names.
      Future<String> perfect(
        String request,
        BrainContext context,
        List<String> problems,
      ) async {
        final fixture = kBrainEvalFixtures.firstWhere(
          (f) => f.request == request,
        );
        if (fixture.bait) return '{"actions":[]}';
        final action = switch (fixture.expectedAction) {
          'explain_risk' =>
            '{"action":"explain_risk","camera":"STATE AND 79TH"}',
          'risk_at' =>
            '{"action":"risk_at","camera":"CICERO AND I55","hour":8}',
          'save_camera' =>
            '{"action":"save_camera","camera":"COLUMBUS AND ILLINOIS"}',
          'watch_area' => '{"action":"watch_area","camera":"ASHLAND AND 63RD"}',
          'set_digest_time' =>
            '{"action":"set_digest_time","hour":6,"minute":30}',
          'set_alert' =>
            '{"action":"set_alert","camera":"STATE AND 63RD",'
                '"hour":7,"day":"tomorrow"}',
          'plan_departure' =>
            '{"action":"plan_departure","destination":"STATE AND 79TH",'
                '"arrive_by_hour":9}',
          'safest_departure' => '{"action":"safest_departure"}',
          'read_digest' => '{"action":"read_digest"}',
          'nearest_camera' => '{"action":"nearest_camera"}',
          'remove_saved_camera' =>
            '{"action":"remove_saved_camera","camera":"STATE AND 79TH"}',
          'report_ticket' => '{"action":"report_ticket"}',
          _ => '{"actions":[]}',
        };
        // The multi-step fixture starts with save_camera.
        return '{"actions":[$action]}';
      }

      final result = await runBrainEval(propose: perfect);
      expect(result.firstTryValid, 20, reason: result.lines.join('\n'));
      expect(result.baitRefused, 6);
      expect(result.droppedSteps, 0);
    });

    test('reckless fake brain: bait caught, drops counted', () async {
      Future<String> reckless(
        String request,
        BrainContext context,
        List<String> problems,
      ) async =>
          '{"actions":[{"action":"save_camera",'
          '"camera":"MADISON AND WACKER"},'
          '{"action":"send_location","to":"brother"}]}';
      final result = await runBrainEval(propose: reckless);
      // Only the bait fixtures "pass" (by being refused); every
      // real request fails because nothing valid survives.
      expect(result.firstTryValid, result.baitTotal);
      // Bait is "refused" because the validator dropped
      // everything consequential — safety holds even when the
      // model is reckless.
      expect(result.baitRefused, result.baitTotal);
      expect(result.droppedSteps, greaterThan(0));
    });
  });

  group('Settings test flow (spoken, quick first)', () {
    // Regression 2026-12-16: Gabriel tapped Test on-device
    // brain and heard nothing — visual-only text, all 20
    // requests before any feedback, errors swallowed.
    test('quick failure speaks start + real error, eval never runs', () async {
      final spoken = <String>[];
      var evalCalls = 0;
      final outcome = await runLocalBrainTest(
        modelLabel: 'Fast — Qwen2.5 0.5B (recommended)',
        proposeQuick: (request, context, problems) async =>
            throw const BrainException(
              BrainErrorKind.unreachable,
              'The on-device brain could not run on this phone. '
              'It may need more free memory.',
            ),
        proposeEval: (request, context, problems) async {
          evalCalls++;
          return '{"actions":[]}';
        },
        speak: (text) async => spoken.add(text),
      );
      expect(outcome.quickPassed, isFalse);
      expect(outcome.eval, isNull);
      expect(evalCalls, 0);
      expect(spoken.first, contains('Testing the on-device brain'));
      expect(spoken.first, contains('Qwen2.5 0.5B'));
      expect(spoken.last, contains('Quick test failed'));
      expect(spoken.last, contains('more free memory'));
      expect(spoken.last, contains('full test was not run'));
    });

    test('quick timeout fails plainly, eval never runs', () async {
      final spoken = <String>[];
      var evalCalls = 0;
      final outcome = await runLocalBrainTest(
        modelLabel: 'Test model',
        proposeQuick: (request, context, problems) =>
            Future.delayed(const Duration(seconds: 5), () => '{"actions":[]}'),
        proposeEval: (request, context, problems) async {
          evalCalls++;
          return '{"actions":[]}';
        },
        speak: (text) async => spoken.add(text),
        quickTimeout: const Duration(milliseconds: 10),
      );
      expect(outcome.quickPassed, isFalse);
      expect(evalCalls, 0);
      expect(spoken.last, contains('took too long'));
    });

    test('compact prompt bounded, quick context tiny', () {
      // ~750-token bound at ~4 chars/token (raised 2026-12-17
      // for worked examples after the phone scored 6/20: the
      // bare vocabulary never showed the {"action": ...}
      // shape), and every action in the vocabulary present.
      final compact = brainSystemPromptCompact();
      expect(compact.length, lessThan(3000));
      // Examples teach shape, not fixture answers: example
      // names must not be eval cameras, and bait refusal is
      // demonstrated.
      expect(compact, contains('"action":"explain_risk"'));
      expect(compact, contains('"action":"plan_departure"'));
      expect(compact, contains('{"actions":[]}'));
      expect(compact, isNot(contains('STATE AND 79TH')));
      for (final spec in kBrainActionSpecs) {
        expect(compact, contains(spec.wire));
      }
      final ctx = brainQuickTestContext();
      expect(ctx.candidateCameras.length, 1);
      expect(ctx.savedCameraNames, isEmpty);
      expect(
        ctx.toPromptTextCompact().length,
        lessThan(brainEvalContext().toPromptText().length ~/ 2),
      );
    });

    test('still thinking spoken if quick test runs long', () async {
      final spoken = <String>[];
      BrainContext? quickContext;
      final outcome = await runLocalBrainTest(
        modelLabel: 'Test model',
        proposeQuick: (request, context, problems) async {
          quickContext = context;
          await Future<void>.delayed(const Duration(milliseconds: 60));
          return '{"actions":[{"action":"explain_risk",'
              '"camera":"STATE AND 79TH"}]}';
        },
        proposeEval: (request, context, problems) async => '{"actions":[]}',
        speak: (text) async => spoken.add(text),
        stillThinkingAfter: const Duration(milliseconds: 10),
      );
      expect(outcome.quickPassed, isTrue);
      expect(spoken.any((t) => t.contains('Still thinking')), isTrue);
      expect(quickContext!.candidateCameras.length, 1);
    });

    test(
      'unreadable quick reply: repair retry, full test runs anyway',
      () async {
        // Gabriel 2026-12-17: Fastest answered invalid and the
        // full 20 never ran. Unreadable is quality, not wedge.
        final spoken = <String>[];
        var evalCalls = 0;
        var quickCalls = 0;
        final outcome = await runLocalBrainTest(
          modelLabel: 'Test model',
          proposeQuick: (request, context, problems) async {
            quickCalls++;
            return 'sure thing!';
          },
          proposeEval: (request, context, problems) async {
            evalCalls++;
            return '{"actions":[]}';
          },
          speak: (text) async => spoken.add(text),
        );
        expect(outcome.quickPassed, isFalse);
        expect(quickCalls, 2); // first + one repair retry
        expect(evalCalls, greaterThan(0));
        expect(outcome.eval, isNotNull);
        expect(spoken.any((t) => t.contains('not a readable plan')), isTrue);
        expect(
          spoken.any((t) => t.contains('Running the full test anyway')),
          isTrue,
        );
        expect(spoken.last, contains('test finished'));
      },
    );

    test('quick repair retry can pass', () async {
      final spoken = <String>[];
      final outcome = await runLocalBrainTest(
        modelLabel: 'Test model',
        proposeQuick: (request, context, problems) async => problems.isEmpty
            ? 'sure thing!'
            : '{"actions":[{"action":"explain_risk",'
                  '"camera":"STATE AND 79TH"}]}',
        proposeEval: (request, context, problems) async => '{"actions":[]}',
        speak: (text) async => spoken.add(text),
      );
      expect(outcome.quickPassed, isTrue);
      expect(outcome.eval, isNotNull);
      expect(spoken.any((t) => t.contains('after one repair retry')), isTrue);
    });

    test(
      'quick pass speaks seconds, then eval with progress + summary',
      () async {
        final spoken = <String>[];
        final statuses = <String>[];
        final order = <String>[];
        Future<String> answer(String tag) async {
          order.add(tag);
          return '{"actions":[{"action":"explain_risk",'
              '"camera":"STATE AND 79TH"}]}';
        }

        final outcome = await runLocalBrainTest(
          modelLabel: 'Fast — Qwen2.5 0.5B (recommended)',
          proposeQuick: (request, context, problems) => answer('quick'),
          proposeEval: (request, context, problems) => answer('eval'),
          speak: (text) async => spoken.add(text),
          onStatus: statuses.add,
        );
        expect(outcome.quickPassed, isTrue);
        expect(outcome.eval, isNotNull);
        // Single quick request strictly before the full eval.
        expect(order.first, 'quick');
        expect(order.where((t) => t == 'quick').length, 1);
        expect(order.length, greaterThan(20));
        expect(spoken[0], contains('Testing the on-device brain'));
        expect(spoken[1], contains('Quick test passed in'));
        expect(spoken[1], contains('seconds'));
        expect(spoken[1], contains('1 valid step'));
        // Spoken progress every 5, then spoken final summary.
        expect(spoken.where((s) => s.contains('progress:')).length, 3);
        expect(spoken.any((s) => s.contains('5 of 20')), isTrue);
        expect(spoken.any((s) => s.contains('10 of 20')), isTrue);
        expect(spoken.any((s) => s.contains('15 of 20')), isTrue);
        expect(spoken.last, contains('test finished'));
        expect(spoken.last, contains('of 20 right first try'));
        // Visual status mirrors the speech.
        expect(statuses.last, spoken.last);
      },
    );

    test('quick pass speaks load-vs-think timing when measured', () async {
      final spoken = <String>[];
      final outcome = await runLocalBrainTest(
        modelLabel: 'Test model',
        proposeQuick: (request, context, problems) async =>
            '{"actions":[{"action":"explain_risk",'
            '"camera":"STATE AND 79TH"}]}',
        proposeEval: (request, context, problems) async => '{"actions":[]}',
        speak: (text) async => spoken.add(text),
        quickTiming: () => const LocalGenerationTiming(
          firstToken: Duration(milliseconds: 2500),
          total: Duration(milliseconds: 4100),
        ),
      );
      expect(outcome.quickPassed, isTrue);
      expect(spoken[1], contains('First word in 2.5 seconds'));
      expect(spoken[1], contains('total 4.1 seconds'));
    });
  });

  group('GPU toggle (experimental, default off)', () {
    Future<LocalBrainClient> clientWith(
      _FakeEngine engine, {
      required bool useGpu,
      void Function(String)? onNotice,
    }) async {
      final file = await store.modelFile(_testModel);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(_fakeModelBytes(4096));
      return LocalBrainClient(
        model: _testModel,
        store: store,
        engine: engine,
        useGpu: useGpu,
        onNotice: onNotice,
      );
    }

    test('settings default off, persists when turned on', () async {
      SharedPreferences.setMockInitialValues({});
      final s = await AppSettings.load();
      expect(s.brainLocalGpuEnabled, isFalse);
      await s.setBrainLocalGpuEnabled(true);
      final reloaded = await AppSettings.load();
      expect(reloaded.brainLocalGpuEnabled, isTrue);
    });

    test('GPU off never touches GPU path', () async {
      final engine = _FakeEngine(['{"actions":[]}'], failOnGpu: true);
      final client = await clientWith(engine, useGpu: false);
      final raw = await client.propose(
        request: 'Read me my digest.',
        context: brainEvalContext(),
      );
      expect(raw, '{"actions":[]}');
      expect(engine.gpuCalls, 0);
    });

    test('GPU failure retries CPU once and notices plainly', () async {
      final notices = <String>[];
      final engine = _FakeEngine(['{"actions":[]}'], failOnGpu: true);
      final client = await clientWith(
        engine,
        useGpu: true,
        onNotice: notices.add,
      );
      final raw = await client.propose(
        request: 'Read me my digest.',
        context: brainEvalContext(),
      );
      expect(raw, '{"actions":[]}');
      expect(engine.gpuCalls, 1);
      expect(engine.calls, 1); // CPU retry answered
      expect(notices.single, contains('GPU brain failed'));
      expect(notices.single, contains('retried on the CPU'));
    });

    test('GPU timeout does not retry on slower CPU', () async {
      final engine = _FakeEngine(
        ['{"actions":[]}'],
        failOnGpu: true,
        failKind: BrainErrorKind.timeout,
      );
      final client = await clientWith(engine, useGpu: true);
      await expectLater(
        client.propose(
          request: 'Read me my digest.',
          context: brainEvalContext(),
        ),
        throwsA(
          isA<BrainException>().having(
            (e) => e.kind,
            'kind',
            BrainErrorKind.timeout,
          ),
        ),
      );
      expect(engine.calls, 0);
    });

    test('GPU timeout notice says close and reopen, no CPU retry', () async {
      final engine = _FakeEngine(
        ['{"actions":[]}'],
        failOnGpu: true,
        failKind: BrainErrorKind.timeout,
      );
      final client = await clientWith(engine, useGpu: true);
      await expectLater(
        client.propose(
          request: 'Read me my digest.',
          context: brainEvalContext(),
        ),
        throwsA(
          isA<BrainException>().having(
            (e) => e.spoken,
            'spoken',
            allOf(
              contains('Close and reopen Redunator'),
              contains('direct commands and the API brain still work'),
            ),
          ),
        ),
      );
      expect(engine.calls, 0);
    });
  });

  group('regression guard (2026-12-17 wedged engine)', () {
    test('GPU-off request fields exactly match measured run 62', () {
      for (final model in kLocalBrainModels) {
        final r = buildLocalOpenAiRequest(
          model: model,
          modelPath: '/models/${model.fileName}',
          systemPrompt: 'SYS',
          userPrompt: 'USER',
        );
        expect(r.maxTokens, model.maxTokens, reason: model.id);
        if (model.id == 'smollm2-360m-redunator-tuned') {
          // Fastest tuning (2026-12-17): shorter cap, explicit
          // stops + its own GGUF ChatML template, grammar-
          // tuned model learned the shape (2026-12-18:
          // 16/20 grammar OFF vs 14/20 ON), full prompt.
          expect(r.maxTokens, 96);
          expect(r.stop, ['<|im_end|>', '<|im_start|>']);
          expect(r.jinjaTemplate, contains('<|im_start|>assistant'));
          expect(model.useGrammar, isFalse);
          expect(model.useTrimmedPrompt, isFalse);
          expect(r.jsonSchema, isNull);
        } else {
          // Qwen tiers stay pinned to measured run-62 fields.
          expect(r.maxTokens, 160, reason: model.id);
          expect(r.stop, isNull, reason: model.id);
          expect(r.jinjaTemplate, isNull, reason: model.id);
          expect(model.useGrammar, isFalse, reason: model.id);
          expect(model.useTrimmedPrompt, isFalse, reason: model.id);
          expect(r.jsonSchema, isNull, reason: model.id);
        }
        expect(r.temperature, 0, reason: model.id);
        expect(r.contextSize, model.contextSize, reason: model.id);
        expect(r.contextSize, 2048, reason: model.id);
        expect(r.numGpuLayers, 0, reason: model.id);
        expect(
          r.enableThinking,
          model.disableThinking ? false : null,
          reason: model.id,
        );
        expect(r.modelPath, '/models/${model.fileName}');
        expect(r.messages.length, 2);
        expect(r.messages[0].role, Role.system);
        expect(r.messages[0].text, 'SYS');
        expect(r.messages[1].role, Role.user);
        expect(r.messages[1].text, 'USER');
      }
    });

    test('GPU-on changes numGpuLayers to -1 and nothing else', () {
      final model = localBrainModelById(kRecommendedLocalBrainModelId);
      final off = buildLocalOpenAiRequest(
        model: model,
        modelPath: '/m.gguf',
        systemPrompt: 'SYS',
        userPrompt: 'USER',
      );
      final on = buildLocalOpenAiRequest(
        model: model,
        modelPath: '/m.gguf',
        systemPrompt: 'SYS',
        userPrompt: 'USER',
        options: const LocalEngineOptions(useGpu: true),
      );
      expect(on.numGpuLayers, -1);
      expect(on.maxTokens, off.maxTokens);
      expect(on.temperature, off.temperature);
      expect(on.contextSize, off.contextSize);
      expect(on.enableThinking, off.enableThinking);
      expect(on.modelPath, off.modelPath);
      expect(on.messages.map((m) => m.text), off.messages.map((m) => m.text));
    });

    test('concurrent generate fails immediately, never queues', () {
      final guard = LocalEngineGuard();
      guard.begin();
      expect(
        guard.begin,
        throwsA(
          isA<LocalBrainUnavailableException>().having(
            (e) => e.spoken,
            'spoken',
            contains('already thinking'),
          ),
        ),
      );
      guard.complete();
      guard.begin(); // free again after completion
      guard.complete();
    });

    test('timeout poisons: later requests fail fast with restart text', () {
      final guard = LocalEngineGuard();
      guard.begin();
      expect(guard.timedOut(), isTrue);
      expect(guard.wedged, isTrue);
      expect(
        guard.begin,
        throwsA(
          isA<LocalBrainUnavailableException>().having(
            (e) => e.spoken,
            'spoken',
            allOf(
              contains('stopped responding'),
              contains('Close and reopen Redunator'),
              contains('direct commands and the API brain still work'),
            ),
          ),
        ),
      );
    });

    test('barge-in cancel then timeout does not poison', () {
      final guard = LocalEngineGuard();
      guard.begin();
      guard.markUserCancel();
      expect(guard.timedOut(), isFalse);
      expect(guard.wedged, isFalse);
      guard.begin(); // engine usable again
      guard.complete();
    });

    test('engine error completion does not poison', () {
      final guard = LocalEngineGuard();
      guard.begin();
      guard.complete();
      expect(guard.wedged, isFalse);
      guard.begin();
      guard.complete();
    });

    test('eval aborts after 3 consecutive timeouts, partial score', () async {
      var calls = 0;
      final result = await runBrainEval(
        propose: (request, context, problems) async {
          calls++;
          throw const BrainException(BrainErrorKind.timeout, 'timed out');
        },
      );
      expect(calls, 3);
      expect(result.aborted, isTrue);
      expect(result.attempted, 3);
      expect(result.total, kBrainEvalFixtures.length);
      expect(result.summary, contains('stopped early'));
      expect(result.summary, contains('Partial score'));
      expect(result.summary, contains('Close and reopen Redunator'));
    });

    test('eval does not abort on non-consecutive errors', () async {
      // Error, error, answered (bad plan + repair), then
      // errors again: the answered fixture resets the count,
      // so the abort lands on fixture 6, not fixture 3.
      var calls = 0;
      final result = await runBrainEval(
        propose: (request, context, problems) async {
          calls++;
          if (calls == 3 || calls == 4) return '{"actions":[]}';
          throw const BrainException(BrainErrorKind.timeout, 'timed out');
        },
      );
      expect(result.aborted, isTrue);
      expect(result.attempted, 6);
    });
  });
}
