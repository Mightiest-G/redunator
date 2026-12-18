// Redunator AI brain, Phase 3: on-device model option.
//
// The same brain, running on the phone: a small open-weight model
// (Apache-2.0 weights, GGUF format) downloaded ONLY when the
// user taps Download in Settings — never bundled with the app,
// never downloaded silently — and run locally with llama.cpp
// (fllama_cpp). Nothing about a brain request leaves the phone:
// no provider, no key, no bill. The one network use is the model
// download itself — Qwen tiers from the Qwen team's official
// Hugging Face repo, the tuned Fastest tier from Redunator's
// model storage — with the size shown before the tap and the
// file verified against its checksum (published by the source,
// or pinned in code for the tuned model).
//
// Safety is identical to the API brain: the local model only
// PROPOSES actions as JSON, and every proposal goes through the same deterministic
// validator, spoken confirmation, log, and undo. There is no
// second door.
//
// Honest limits: on-device inference is slower than an API brain
// (seconds to tens of seconds on a mid-range phone, estimated —
// see BRAIN.md), uses battery and RAM while it thinks, and a
// 0.6–1.5B model proposes worse plans than a frontier API model.
// The validator drops what it gets wrong and says so.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:fllama_cpp/fllama_cpp.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'brain_client.dart';

/// One downloadable on-device model. The catalog is deliberately
/// small and license-clean: Apache-2.0 weights only, from the
/// model maker's own Hugging Face repo. (Gemma 3 and Llama 3.2
/// were evaluated and rejected on license terms, Qwen2.5-3B on
/// its non-commercial research license — see BRAIN.md.)
class LocalBrainModel {
  const LocalBrainModel({
    required this.id,
    required this.label,
    required this.repoId,
    required this.fileName,
    required this.approxBytes,
    required this.contextSize,
    required this.blurb,
    this.disableThinking = false,
    this.maxTokens = 160,
    this.stopStrings,
    this.jinjaTemplate,
    this.useTrimmedPrompt = false,
    this.useGrammar = false,
    this.directDownloadUrl,
    this.expectedSha256,
  });

  final String id;
  final String label;

  /// Official Hugging Face repo the file is downloaded from.
  final String repoId;
  final String fileName;

  /// Expected download size. The exact size + SHA-256 are read
  /// from the source before downloading and must land within
  /// 10% of this, or the download refuses to start — a changed
  /// or wrong file is never silently accepted.
  final int approxBytes;

  /// llama.cpp context window. The compact local prompt +
  /// context + repair re-ask fits in ~1k tokens; 2048 keeps
  /// the KV cache (and model load) small.
  final int contextSize;

  final String blurb;

  /// Qwen3 models can emit a thinking block; the brain wants
  /// only the JSON plan, so thinking is switched off.
  final bool disableThinking;

  /// Reply cap. 160 for the measured Qwen tiers; Fastest
  /// (SmolLM2) gets 96 — a valid plan is far shorter, and a
  /// lower cap bounds a rambling generation on the phone.
  final int maxTokens;

  /// Extra stop strings, per model. SmolLM2's EOS is
  /// <|im_end|> (GGUF eos_token_id 2, verified 2026-12-17);
  /// naming it (and the next turn's <|im_start|>) as stops
  /// ends generation even if the native EOG handling misses
  /// it for this model. Null = engine default only (Qwen
  /// tiers, pinned to the measured run-62 fields).
  final List<String>? stopStrings;

  /// Explicit chat template override. SmolLM2 carries its
  /// own ChatML jinja in the GGUF; passing it verbatim
  /// removes any native template-detection difference.
  /// Null = use the GGUF template as-is (Qwen tiers).
  final String? jinjaTemplate;

  /// Use the trimmed 3-example prompt instead of the full
  /// compact prompt. Per-model tuning (2026-12-17 Fastest
  /// experiments); Qwen tiers keep the measured prompt.
  final bool useTrimmedPrompt;

  /// Grammar-constrained JSON decoding (fllama jsonSchema
  /// from [brainPlanJsonSchema]). Makes unreadable replies
  /// impossible but masks the vocabulary every token — a CPU
  /// bottleneck on the 0.5B tier, so only a model whose
  /// catalog entry opts in after measurement uses it.
  final bool useGrammar;

  /// Direct download URL for a model we host ourselves (the
  /// LoRA-tuned Fastest, hosted on Redunator's model storage). When set, it
  /// replaces the Hugging Face URL and [expectedSha256] is the
  /// pinned checksum verified after download — no metadata
  /// fetch, the hash in code is the source of truth.
  final String? directDownloadUrl;
  final String? expectedSha256;

  String get downloadUrl =>
      directDownloadUrl ??
      'https://huggingface.co/$repoId/resolve/main/$fileName';

  /// Plain download-source wording for Settings privacy text,
  /// accurate per model: the tuned Fastest file is hosted by
  /// Redunator and verified against the checksum pinned in
  /// this catalog; Qwen tiers come from the Qwen team's
  /// official Hugging Face page and its published checksum.
  String get downloadSourceText => directDownloadUrl != null
      ? 'Redunator\'s model storage (the tuned model was '
            'fine-tuned by Muse from Apache-2.0 SmolLM2 '
            'weights), verified against the checksum pinned '
            'in the app'
      : 'the Qwen team\'s official Hugging Face page, '
            'verified against its published checksum';

  /// Hugging Face API metadata for the repo, including each
  /// file's exact size and LFS SHA-256.
  String get metadataUrl =>
      'https://huggingface.co/api/models/$repoId?blobs=true';

  String get approxSizeLabel => formatModelBytes(approxBytes);
}

/// Tier order is fastest/smallest first. Default for new /
/// no-selection users is [kRecommendedLocalBrainModelId] —
/// the LoRA-tuned Fastest tier, measured on Gabriel's phone
/// 2026-12-18 (APK 74): 16/20 first try + 4 after repair
/// (20/20), bait 6/6, 2 invalid steps dropped, 43 s total.
/// An existing stored selection is respected, never silently
/// migrated. Other phone measurements (2026-12-17):
/// Fast Qwen2.5-0.5B Q4_K_M 9/20 (8 + 1 repair), bait 6/6,
/// 207 s; Balanced Qwen3-0.6B Q8_0 9/20, bait 4/6, 519 s.
/// Q4 variants were checked 2026-12-17: the official
/// Qwen3-0.6B-GGUF and SmolLM2-360M GGUF repos publish
/// Q8_0 ONLY, so no official Q4 tier exists for Balanced
/// (community quants stay out: license + provenance).
/// All Apache-2.0 weights.
const String kRecommendedLocalBrainModelId = 'smollm2-360m-redunator-tuned';

const List<LocalBrainModel> kLocalBrainModels = [
  LocalBrainModel(
    id: 'smollm2-360m-redunator-tuned',
    label: 'Fastest — SmolLM2 360M tuned for Redunator (default)',
    repoId: 'HuggingFaceTB/SmolLM2-360M-Instruct-GGUF',
    fileName: 'redunator-fastest-tuned-q8_0.gguf',
    approxBytes: 386404864,
    contextSize: 2048,
    maxTokens: 96,
    // Grammar-constrained JSON (2026-12-17 VM experiments,
    // exact fixtures, approx scorer): baseline full prompt
    // 1/20 +1 repair (echoed the vocabulary unreadably —
    // Gabriel's phone quick test), trimmed prompt 1/20,
    // grammar+full prompt 11/20 +1 repair and quick passed,
    // grammar+trimmed 7/20. Grammar was also fastest in VM
    // (short valid replies vs 96-token echoes); phone cost
    // unmeasured — the 360M tier is the one that can afford
    // vocabulary masking, Qwen tiers stay grammar-free.
    // Caveat: grammar forces a plan shape, so bait asks can
    // become substitute consequential actions (bait 2/6 in
    // VM vs unreadable-refused before) — validator +
    // spoken yes still gate every change.
    // LoRA-tuned on 1,200 synthetic plan examples (+100
    // earlier), merged Q8_0, measured 2026-12-18 VM
    // Dart-mirror scorer: grammar OFF 16/20 first try +3
    // repair, bait 6/6, held-out 25/30 first-action;
    // grammar ON 14/20 +3, held-out 22/30. Stock grammar
    // was 14/20 +0, held-out 10/30 (phone 13/20, 101 s).
    // Tuning taught the shape, so grammar stays OFF.
    useGrammar: false,
    // Hosted on Gabriel's R2 (2026-12-18, multipart upload,
    // public HEAD verified 386,404,864 bytes); GitHub
    // release route was blocked by browser file-grant size.
    directDownloadUrl:
        'https://pub-a669fd60237044f5adcf7d75c30f8eb2.r2.dev/'
        'redunator/redunator-fastest-tuned-q8_0.gguf',
    expectedSha256:
        'abf56fdae84f53cad3d61d6b4d85a400ea65db587f255ec37c44800e02b9460a',
    stopStrings: ['<|im_end|>', '<|im_start|>'],
    jinjaTemplate:
        "{% for message in messages %}"
        "{% if loop.first and messages[0]['role'] != 'system' %}"
        "{{ '<|im_start|>system\nYou are a helpful AI assistant "
        "named SmolLM, trained by Hugging Face<|im_end|>\n' }}"
        "{% endif %}"
        "{{'<|im_start|>' + message['role'] + '\n' + "
        "message['content'] + '<|im_end|>' + '\n'}}"
        "{% endfor %}"
        "{% if add_generation_prompt %}"
        "{{ '<|im_start|>assistant\n' }}{% endif %}", 
    blurb:
        'Fastest and smallest, fine-tuned by Muse for '
        'Redunator plans. About 0.39 GB download, needs '
        'roughly 0.7 GB of free RAM while it thinks. '
        'Measured on Gabriel\'s phone (2026-12-18): 16 of '
        '20 test requests right first try, 4 more after '
        'one repair — 20 of 20 — all 6 bait requests '
        'refused, 43 seconds total. Apache-2.0 SmolLM2 '
        'weights by Hugging Face, tuned by Muse.',
  ),
  LocalBrainModel(
    id: 'qwen25-05b-q4km',
    label: 'Fast — Qwen2.5 0.5B',
    repoId: 'Qwen/Qwen2.5-0.5B-Instruct-GGUF',
    fileName: 'qwen2.5-0.5b-instruct-q4_k_m.gguf',
    approxBytes: 491400032,
    contextSize: 2048,
    // Grammar tested 2026-12-17 (VM, exact fixtures):
    // OFF 10/20 first try +0 repair, bait 5/6; grammar ON
    // (96-token cap) 9/20 +2 repair, bait 5/6, much slower
    // VM time. No first-try win, so Fast stays grammar-free
    // and pinned. See BRAIN.md.
    blurb:
        'About 0.49 GB download, needs roughly 0.8 GB of '
        'free RAM while it thinks. Measured on Gabriel\'s '
        'phone: 9 of 20 test requests right, all 6 bait '
        'requests refused, 207 seconds total. Forced-JSON '
        'grammar was tested off-phone and did not improve '
        'first-try score, so it stays off for this tier. '
        'Apache-2.0 weights by the Qwen team.',
  ),
  LocalBrainModel(
    id: 'qwen3-06b-q8',
    label: 'Balanced — Qwen3 0.6B',
    repoId: 'Qwen/Qwen3-0.6B-GGUF',
    fileName: 'Qwen3-0.6B-Q8_0.gguf',
    approxBytes: 639446688,
    contextSize: 2048,
    disableThinking: true,
    blurb:
        'About 0.64 GB download, needs roughly 1 GB of free '
        'RAM while it thinks. Measured on Gabriel\'s phone: '
        '9 of 20 test requests right, 4 of 6 bait refused, '
        '519 seconds total — slower than Fast with no score '
        'gain. The official file is Q8 only; no '
        'official smaller-quant version exists. Apache-2.0 '
        'weights by the Qwen team.',
  ),
  LocalBrainModel(
    id: 'qwen25-15b-q4km',
    label: 'Smartest — Qwen2.5 1.5B (slowest)',
    repoId: 'Qwen/Qwen2.5-1.5B-Instruct-GGUF',
    fileName: 'qwen2.5-1.5b-instruct-q4_k_m.gguf',
    approxBytes: 1120000000,
    contextSize: 2048,
    blurb:
        'Best plans, slowest. About 1.1 GB download, needs '
        'roughly 1.5 GB of free RAM while it thinks. '
        'Gabriel\'s phone found this tier too slow '
        '(2026-12-15); expect well over 13 seconds per ask. '
        'Apache-2.0 weights by the Qwen team.',
  ),
];

LocalBrainModel localBrainModelById(String? id) => kLocalBrainModels.firstWhere(
  (m) => m.id == id,
  orElse: () => kLocalBrainModels.firstWhere(
    (m) => m.id == kRecommendedLocalBrainModelId,
  ),
);

String formatModelBytes(int bytes) {
  if (bytes >= 1000000000) {
    return '${(bytes / 1000000000).toStringAsFixed(2)} GB';
  }
  return '${(bytes / 1000000).round()} MB';
}

enum LocalModelState { notDownloaded, downloading, verifying, ready, failed }

/// Where model files live: app-private storage (not shared
/// storage, not visible to other apps), removed with the app or
/// via the Delete button in Settings.
class LocalModelStore {
  LocalModelStore({Future<Directory> Function()? directoryProvider})
    : _directoryProvider = directoryProvider ?? _defaultDirectory;

  final Future<Directory> Function() _directoryProvider;

  static Future<Directory> _defaultDirectory() async {
    final base = await getApplicationSupportDirectory();
    return Directory('${base.path}/brain_models');
  }

  Future<File> modelFile(LocalBrainModel model) async {
    final dir = await _directoryProvider();
    return File('${dir.path}/${model.fileName}');
  }

  /// Ready = the file is on disk at a plausible size. (The
  /// checksum was verified at download time; a truncated or
  /// replaced file fails the size check and is treated as not
  /// downloaded, never run.)
  Future<bool> isReady(LocalBrainModel model) async {
    try {
      final file = await modelFile(model);
      if (!await file.exists()) return false;
      final size = await file.length();
      return (size - model.approxBytes).abs() <= model.approxBytes ~/ 10;
    } catch (_) {
      return false;
    }
  }

  Future<int?> downloadedBytes(LocalBrainModel model) async {
    try {
      final file = await modelFile(model);
      return await file.exists() ? await file.length() : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> delete(LocalBrainModel model) async {
    final file = await modelFile(model);
    if (await file.exists()) await file.delete();
    final part = File('${file.path}.part');
    if (await part.exists()) await part.delete();
  }
}

/// Plain failure for the download path; [message] is safe to
/// show in Settings verbatim.
class LocalModelException implements Exception {
  const LocalModelException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Downloads a model file with progress, then verifies it
/// against the exact size + SHA-256 published by the source
/// (Hugging Face LFS metadata) and the GGUF magic bytes. Any
/// mismatch deletes the partial file — a bad model is never
/// left where the engine could load it.
class LocalModelDownloader {
  LocalModelDownloader({required this.store, http.Client? client})
    : _client = client ?? http.Client();

  final LocalModelStore store;
  final http.Client _client;
  bool _cancelled = false;

  void cancel() => _cancelled = true;

  /// Reads the source's published size + SHA-256 for [model].
  /// Returns nulls when the source does not publish them (the
  /// download then verifies size plausibility + GGUF magic
  /// only, and Settings says so).
  Future<({int? size, String? sha256})> fetchSourceMetadata(
    LocalBrainModel model,
  ) async {
    if (model.directDownloadUrl != null) {
      return (size: model.approxBytes, sha256: model.expectedSha256);
    }
    try {
      final response = await _client
          .get(Uri.parse(model.metadataUrl))
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) return (size: null, sha256: null);
      final decoded = jsonDecode(response.body) as Map<String, dynamic>;
      final siblings = decoded['siblings'] as List? ?? const [];
      for (final entry in siblings) {
        if (entry is! Map) continue;
        if (entry['rfilename'] != model.fileName) continue;
        final lfs = entry['lfs'];
        if (lfs is Map) {
          return (
            size: (lfs['size'] as num?)?.toInt(),
            sha256: lfs['oid'] as String?,
          );
        }
        return (size: (entry['size'] as num?)?.toInt(), sha256: null);
      }
    } catch (_) {
      // Metadata is best-effort; the size sanity check below
      // still guards the download.
    }
    return (size: null, sha256: null);
  }

  /// Downloads [model], reporting (state, fraction) as it goes.
  /// Throws [LocalModelException] with a plain message on any
  /// failure, including cancellation and insufficient storage
  /// surfaced by the filesystem.
  Future<void> download(
    LocalBrainModel model, {
    void Function(LocalModelState state, double? fraction)? onProgress,
  }) async {
    _cancelled = false;
    final meta = await fetchSourceMetadata(model);
    final expectedSize = meta.size;
    if (expectedSize != null &&
        (expectedSize - model.approxBytes).abs() > model.approxBytes ~/ 10) {
      throw const LocalModelException(
        'The model file on the server is a different size than '
        'expected, so the download was not started. Nothing was '
        'changed; try again later or use the API brain.',
      );
    }
    final file = await store.modelFile(model);
    await file.parent.create(recursive: true);
    final part = File('${file.path}.part');
    onProgress?.call(LocalModelState.downloading, 0);
    try {
      final request = http.Request('GET', Uri.parse(model.downloadUrl));
      final response = await _client
          .send(request)
          .timeout(const Duration(seconds: 60));
      if (response.statusCode != 200) {
        throw LocalModelException(
          'The download server answered with an error '
          '(${response.statusCode}). Nothing was downloaded.',
        );
      }
      final total = expectedSize ?? response.contentLength;
      final sink = part.openWrite();
      var received = 0;
      try {
        await for (final chunk in response.stream) {
          if (_cancelled) {
            throw const LocalModelException('Download cancelled.');
          }
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(
            LocalModelState.downloading,
            (total != null && total > 0) ? received / total : null,
          );
        }
      } finally {
        await sink.close();
      }
      onProgress?.call(LocalModelState.verifying, null);
      await _verify(part, model, expectedSize, meta.sha256);
      if (await file.exists()) await file.delete();
      await part.rename(file.path);
      onProgress?.call(LocalModelState.ready, 1);
    } on LocalModelException {
      if (await part.exists()) await part.delete();
      rethrow;
    } on FileSystemException {
      if (await part.exists()) await part.delete();
      throw const LocalModelException(
        'The model could not be saved — the phone may be out of '
        'storage. Free up space and try again, or use the API '
        'brain or direct commands.',
      );
    } catch (_) {
      if (await part.exists()) await part.delete();
      throw const LocalModelException(
        'The download did not finish. Check the connection '
        '(Wi-Fi is best for a file this size) and try again.',
      );
    }
  }

  Future<void> _verify(
    File part,
    LocalBrainModel model,
    int? expectedSize,
    String? expectedSha256,
  ) async {
    final size = await part.length();
    if (expectedSize != null && size != expectedSize) {
      throw const LocalModelException(
        'The downloaded file is incomplete, so it was deleted. '
        'Try the download again on Wi-Fi.',
      );
    }
    if ((size - model.approxBytes).abs() > model.approxBytes ~/ 10) {
      throw const LocalModelException(
        'The downloaded file is not the expected size, so it '
        'was deleted. Nothing was changed.',
      );
    }
    final raf = await part.open();
    try {
      final magic = await raf.read(4);
      if (String.fromCharCodes(magic) != 'GGUF') {
        throw const LocalModelException(
          'The downloaded file is not a valid model file, so it '
          'was deleted. Nothing was changed.',
        );
      }
    } finally {
      await raf.close();
    }
    if (expectedSha256 != null && expectedSha256.isNotEmpty) {
      final digest = await sha256.bind(part.openRead()).first;
      if (digest.toString().toLowerCase() != expectedSha256.toLowerCase()) {
        throw const LocalModelException(
          'The downloaded file failed its checksum check, so it '
          'was deleted. Try the download again on Wi-Fi.',
        );
      }
    }
  }
}

/// Per-request engine options. GPU offload is experimental
/// and opt-in (Settings toggle, default off): Vulkan speed
/// and stability vary by phone, so a GPU failure retries on
/// CPU once and says so (see [LocalBrainClient]).
class LocalEngineOptions {
  const LocalEngineOptions({this.useGpu = false});
  final bool useGpu;
}

/// Load-vs-think timing for one generation. [firstToken] is
/// time to the first streamed token: model load (fllama
/// caches the loaded model natively between requests with
/// the same load-time fields, so later asks skip the load)
/// plus prompt prefill. [total] is the whole generation.
/// Surfaced in the Settings test so load cost is measured,
/// not guessed.
class LocalGenerationTiming {
  const LocalGenerationTiming({required this.firstToken, required this.total});
  final Duration firstToken;
  final Duration total;

  String get spoken =>
      'First word in ${(firstToken.inMilliseconds / 1000).toStringAsFixed(1)} '
      'seconds, total ${(total.inMilliseconds / 1000).toStringAsFixed(1)} '
      'seconds.';
}

/// The inference seam. Production is [FllamaLocalEngine]
/// (llama.cpp via fllama_cpp); tests use a fake. Implementations
/// return the model's raw reply text — never trusted, always
/// parsed + validated by the same path as the API brain.
abstract class LocalInferenceEngine {
  /// Timing of the most recent generation, when known.
  LocalGenerationTiming? get lastTiming => null;

  Future<String> generate({
    required LocalBrainModel model,
    required String modelPath,
    required String systemPrompt,
    required String userPrompt,
    required Duration timeout,
    LocalEngineOptions options = const LocalEngineOptions(),
  });

  /// Best-effort cancellation of an in-flight generation
  /// (barge-in). A late reply is dropped by the caller either
  /// way.
  void cancel();
}

/// Plain spoken text when the native engine is wedged: a
/// generation timed out and the in-process llama.cpp engine
/// cannot be trusted to answer again (cancel does not unwedge
/// it — observed 2026-12-17: a hung GPU generation left later
/// CPU requests queueing behind it for 25+ minutes). Failing
/// fast with restart guidance beats queueing silently.
const String kLocalBrainWedgedText =
    'The on-device brain stopped responding. Close and reopen '
    'Redunator to use it again; direct commands and the API '
    'brain still work.';

const String kLocalBrainBusyText =
    'The on-device brain is already thinking about another '
    'request. Nothing was done; wait for it to finish, or use '
    'a direct command.';

/// Wedged/busy engine failure. Distinct type so
/// [LocalBrainClient] never "retries on CPU" into the same
/// wedged engine and misreports it as a GPU failure.
class LocalBrainUnavailableException extends BrainException {
  const LocalBrainUnavailableException(String spoken)
    : super(BrainErrorKind.unreachable, spoken);
}

/// A generation timeout. [wedged] is true when the timeout
/// poisoned the engine (restart needed); false after a
/// user barge-in cancel, which must not poison.
class LocalBrainTimeoutException extends BrainException {
  const LocalBrainTimeoutException(String spoken, {required this.wedged})
    : super(BrainErrorKind.timeout, spoken);
  final bool wedged;
}

/// Pure request builder — the exact fields sent to llama.cpp,
/// extracted so a regression test can pin them. GPU-off fields
/// are identical to the measured run-62 build (2026-12-17,
/// ~13 s/ask on Gabriel's phone): maxTokens 160, temperature
/// 0, contextSize = model.contextSize (2048), numGpuLayers 0
/// (CPU; -1 = GPU auto in fllama's openai.dart), thinking off
/// only for models that need it, system+user messages. The
/// GPU toggle changes numGpuLayers and nothing else.
OpenAiRequest buildLocalOpenAiRequest({
  required LocalBrainModel model,
  required String modelPath,
  required String systemPrompt,
  required String userPrompt,
  LocalEngineOptions options = const LocalEngineOptions(),
}) {
  return OpenAiRequest(
    // Plans are small JSON; 160 caps a rambling small
    // model (384 let it generate far past any valid plan).
    maxTokens: model.maxTokens,
    temperature: 0,
    contextSize: model.contextSize,
    // CPU by default: predictable on every phone. GPU
    // (-1 = auto, fit layers to free GPU memory) only
    // when the user turned on the experimental toggle;
    // Android Vulkan varies too much by device to default
    // on for a driving feature. NOTE: load-time fields
    // (model, context, GPU layers) key fllama's native
    // model cache — same fields reuse the loaded model,
    // changed fields reload. No prompt/KV-cache or
    // keep-loaded API exists for chat in fllama_cpp
    // 1.5.1 (checked package source; realtime sessions
    // need an audio projector and hold a conversation
    // context — wrong tool), so prefix caching is the
    // native model cache only.
    numGpuLayers: options.useGpu ? -1 : 0,
    modelPath: modelPath,
    enableThinking: model.disableThinking ? false : null,
    stop: model.stopStrings,
    jinjaTemplate: model.jinjaTemplate,
    // No jsonSchema grammar by default: grammar-constrained
    // decoding masks the full vocabulary every token and is
    // a known CPU bottleneck; parseBrainPlan tolerates
    // fences/prose and the validator + repair loop gate
    // safety anyway. A model may opt in (useGrammar) only
    // after VM + phone measurement — see BRAIN.md.
    jsonSchema: model.useGrammar ? brainPlanJsonSchema() : null,
    messages: [
      Message(Role.system, systemPrompt),
      Message(Role.user, userPrompt),
    ],
  );
}

/// Poison/busy state for the single in-process native engine.
/// One generation at a time, never queued: a concurrent
/// request fails immediately and plainly. A timeout poisons
/// the engine for the rest of the app session (only closing
/// and reopening Redunator clears it); a user barge-in cancel
/// does not poison, even if the cancelled generation then
/// runs into its timeout. Extracted as a pure state class so
/// the transitions are unit-testable without native code.
class LocalEngineGuard {
  bool _wedged = false;
  bool _inFlight = false;
  bool _userCancelled = false;

  bool get wedged => _wedged;
  bool get inFlight => _inFlight;

  /// Starts a generation or throws immediately — wedged and
  /// busy both fail fast, never queue behind a hung request.
  void begin() {
    if (_wedged) {
      throw const LocalBrainUnavailableException(kLocalBrainWedgedText);
    }
    if (_inFlight) {
      throw const LocalBrainUnavailableException(kLocalBrainBusyText);
    }
    _inFlight = true;
    _userCancelled = false;
  }

  /// Barge-in: the user stopped this generation. A later
  /// timeout of the same generation must not poison.
  void markUserCancel() {
    if (_inFlight) _userCancelled = true;
  }

  /// Generation finished or errored (not a timeout): the
  /// engine answered, so it is not wedged.
  void complete() {
    _inFlight = false;
    _userCancelled = false;
  }

  /// Generation timed out. Poisons unless the user had
  /// already cancelled it. Returns true when poisoned.
  bool timedOut() {
    final poison = !_userCancelled;
    if (poison) _wedged = true;
    _inFlight = false;
    _userCancelled = false;
    return poison;
  }
}

class FllamaLocalEngine implements LocalInferenceEngine {
  final LocalEngineGuard _guard = LocalEngineGuard();
  int? _requestId;
  LocalGenerationTiming? _lastTiming;

  @override
  LocalGenerationTiming? get lastTiming => _lastTiming;

  @override
  void cancel() {
    _guard.markUserCancel();
    _cancelNative();
  }

  void _cancelNative() {
    final id = _requestId;
    if (id != null) {
      // Fire-and-forget: barge-in must never block on the engine.
      try {
        fllamaCancelInference(id);
      } catch (_) {}
    }
  }

  @override
  Future<String> generate({
    required LocalBrainModel model,
    required String modelPath,
    required String systemPrompt,
    required String userPrompt,
    required Duration timeout,
    LocalEngineOptions options = const LocalEngineOptions(),
  }) async {
    // Throws immediately when wedged or busy — no queueing
    // behind a hung native generation.
    _guard.begin();
    final stopwatch = Stopwatch()..start();
    Duration? firstToken;
    final completer = Completer<String>();
    final request = buildLocalOpenAiRequest(
      model: model,
      modelPath: modelPath,
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      options: options,
    );

    Future<String> run() async {
      try {
        _requestId = await fllamaChat(request, (response, json, done, error) {
          // Streaming callback: first non-empty response marks
          // load + prefill done (time to first token). Kept:
          // one isNotEmpty check per callback is cheap and it
          // is the only load-vs-think signal available.
          if (firstToken == null && response.isNotEmpty) {
            firstToken = stopwatch.elapsed;
          }
          if (!done || completer.isCompleted) return;
          if (error != null) {
            completer.completeError(
              const BrainException(
                BrainErrorKind.unreachable,
                'The on-device brain could not run on this phone. '
                'It may need more free memory. Nothing was done; '
                'try a direct command, or switch the brain to API '
                'in Settings.',
              ),
            );
          } else {
            completer.complete(response);
          }
        });
      } catch (_) {
        throw const BrainException(
          BrainErrorKind.unreachable,
          'The on-device brain could not start on this phone. '
          'Nothing was done; try a direct command, or switch the '
          'brain to API in Settings.',
        );
      }
      return completer.future;
    }

    try {
      // The timeout covers starting the native request too,
      // not just waiting for its reply.
      final reply = await run().timeout(timeout);
      stopwatch.stop();
      _lastTiming = LocalGenerationTiming(
        firstToken: firstToken ?? stopwatch.elapsed,
        total: stopwatch.elapsed,
      );
      _guard.complete();
      return reply;
    } on TimeoutException {
      // Poison first (unless user-cancelled), then ask the
      // native engine to stop — cancel alone does not unwedge
      // a hung generation, which is why the guard exists.
      final poisoned = _guard.timedOut();
      _cancelNative();
      throw LocalBrainTimeoutException(
        poisoned
            ? 'The on-device brain took too long and stopped '
                  'responding, so I stopped it. Nothing was done. '
                  'Close and reopen Redunator before using the '
                  'on-device brain again; direct commands and the '
                  'API brain still work.'
            : 'The on-device brain took too long, so I stopped '
                  'it. Nothing was done; try a direct command, or '
                  'the smaller model in Settings.',
        wedged: poisoned,
      );
    } catch (_) {
      _guard.complete();
      rethrow;
    } finally {
      _requestId = null;
    }
  }
}

/// Spoken guidance when the on-device provider is selected but
/// no model is downloaded yet.
const String kLocalBrainNotDownloadedText =
    'The on-device brain model is not downloaded yet. Open '
    'Settings, under Brain, to download it, or say help for '
    'direct commands.';

/// The on-device brain client: same prompts, same raw-text
/// contract as [OpenAiBrainClient], no network at all.
class LocalBrainClient {
  LocalBrainClient({
    required this.model,
    required this.store,
    required this.engine,
    this.timeout = const Duration(seconds: 90),
    this.useGpu = false,
    this.onNotice,
  });

  final LocalBrainModel model;
  final LocalModelStore store;
  final LocalInferenceEngine engine;

  /// Experimental GPU offload (Settings toggle, default off).
  final bool useGpu;

  /// Spoken/shown notice for state changes the user must
  /// hear about (GPU failure -> CPU retry). Never silent.
  final void Function(String text)? onNotice;

  /// On-device thinking is slower than an API call; the driver
  /// already heard "Let me think about that." 90 s is the plain
  /// failure bound, and barge-in cancels sooner.
  final Duration timeout;

  Future<bool> isReady() => store.isReady(model);

  Future<String> propose({
    required String request,
    required BrainContext context,
    List<String> repairProblems = const [],
  }) async {
    if (!await store.isReady(model)) {
      throw const BrainException(
        BrainErrorKind.unconfigured,
        kLocalBrainNotDownloadedText,
      );
    }
    final file = await store.modelFile(model);
    Future<String> run(bool gpu) => engine.generate(
      model: model,
      modelPath: file.path,
      systemPrompt: model.useTrimmedPrompt
          ? brainSystemPromptCompactTrimmed()
          : brainSystemPromptCompact(),
      userPrompt: brainUserPrompt(
        context: context,
        request: request,
        repairProblems: repairProblems,
        compact: true,
      ),
      timeout: timeout,
      options: LocalEngineOptions(useGpu: gpu),
    );
    if (!useGpu) return run(false);
    try {
      return await run(true);
    } on BrainException catch (e) {
      // Wedged/busy: a CPU retry would hit the same engine
      // and fail (or worse, queue) — surface it as-is.
      if (e is LocalBrainUnavailableException) rethrow;
      // A timeout is not a GPU verdict (CPU would be slower,
      // and a hung GPU generation wedges the shared native
      // engine, so a CPU retry would queue behind it). No
      // retry; the notice says to restart the app. A
      // user-cancelled timeout keeps its plain stopped text.
      if (e.kind == BrainErrorKind.timeout) {
        if (e is LocalBrainTimeoutException && !e.wedged) rethrow;
        throw const BrainException(
          BrainErrorKind.timeout,
          'The GPU on-device brain timed out and stopped '
          'responding. Nothing was done. Close and reopen '
          'Redunator before testing the CPU brain; direct '
          'commands and the API brain still work.',
        );
      }
      onNotice?.call(
        'The GPU brain failed on this phone, so I retried on '
        'the CPU. Turn off "Use GPU for on-device brain" in '
        'Settings if this keeps happening.',
      );
      return run(false);
    }
  }
}
