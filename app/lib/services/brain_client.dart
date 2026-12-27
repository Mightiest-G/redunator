// Redunator AI brain, Phase 1: provider settings, secure key
// storage, and the OpenAI-compatible brain client.
//
// The brain is the USER'S OWN model account: they pick a
// provider, paste their own API key in Settings, and pay that
// provider directly. Redunator ships no key, runs no brain
// server, and adds no paid account of its own. The key lives in
// platform secure storage (Android Keystore via
// flutter_secure_storage), never in SharedPreferences, never in
// logs, and is only ever sent to the base URL the user chose.
//
// PRIVACY — exactly what leaves the device when the brain wakes
// (also in docs/privacy-policy.md and Settings copy):
//   * the driver's spoken request, as text (recognition itself
//     stays on-device; no audio ever leaves);
//   * the current local time and weekday;
//   * the current digest time;
//   * saved-camera names and watch-area names;
//   * a short list of candidate camera names (public Chicago
//     intersections) whose names overlap the request, with
//     their typical risk band.
// NEVER sent: GPS coordinates or trails, device id, ticket
// reports, contacts, or anything from other apps. The nearest-
// camera action is computed on-device; the brain only proposes
// it. Provider choice stays in Settings — voice can never
// supply a provider, URL, model, or key (Cocoonance rule).
import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import 'brain_action.dart';
import 'voice_command_parser.dart' show normalizeCameraName;

/// Where the brain runs. [api] is the user's own provider key
/// (Phase 1); [onDevice] is a downloaded small model running on
/// the phone itself (Phase 3, brain_local.dart) — same prompts,
/// same validator, nothing leaves the device.
enum BrainProvider { none, api, onDevice }

BrainProvider brainProviderFromName(String? name) => switch (name) {
  'api' => BrainProvider.api,
  'on_device' => BrainProvider.onDevice,
  _ => BrainProvider.none,
};

String brainProviderName(BrainProvider provider) => switch (provider) {
  BrainProvider.none => 'none',
  BrainProvider.api => 'api',
  BrainProvider.onDevice => 'on_device',
};

/// One provider preset: picking it fills the base URL AND a
/// working default model, so setup is key-only (Gabriel,
/// 2026-12-15: "all you have to do is enter your API key").
/// Base URL and model stay editable under Settings → Brain →
/// Advanced. Same preset list shape as Cocoonance's
/// api_client.py — every entry speaks the OpenAI-compatible
/// /chat/completions API.
class BrainPreset {
  const BrainPreset({
    required this.id,
    required this.label,
    required this.baseUrl,
    required this.needsKey,
    required this.modelHint,
    this.defaultModel = '',
  });

  final String id;
  final String label;
  final String baseUrl;
  final bool needsKey;

  /// Placeholder example for the Advanced model field.
  final String modelHint;

  /// Model used when the user never opens Advanced. Empty for
  /// local/custom presets, where no safe default exists.
  final String defaultModel;
}

const List<BrainPreset> kBrainPresets = [
  BrainPreset(
    id: 'gemini',
    label: 'Google Gemini',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    needsKey: true,
    modelHint: 'e.g. gemini-3.5-flash-lite',
    defaultModel: 'gemini-3.5-flash-lite',
  ),
  BrainPreset(
    id: 'openai',
    label: 'OpenAI',
    baseUrl: 'https://api.openai.com/v1',
    needsKey: true,
    modelHint: 'e.g. gpt-4o-mini',
    defaultModel: 'gpt-4o-mini',
  ),
  BrainPreset(
    id: 'grok',
    label: 'Grok (xAI)',
    baseUrl: 'https://api.x.ai/v1',
    needsKey: true,
    modelHint: 'e.g. grok-4-fast',
    defaultModel: 'grok-4-fast',
  ),
  BrainPreset(
    id: 'deepseek',
    label: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com/v1',
    needsKey: true,
    modelHint: 'e.g. deepseek-chat',
    defaultModel: 'deepseek-chat',
  ),
  BrainPreset(
    id: 'openrouter',
    label: 'OpenRouter',
    baseUrl: 'https://openrouter.ai/api/v1',
    needsKey: true,
    modelHint: 'e.g. openai/gpt-4o-mini',
    defaultModel: 'openai/gpt-4o-mini',
  ),
  BrainPreset(
    id: 'groq',
    label: 'Groq',
    baseUrl: 'https://api.groq.com/openai/v1',
    needsKey: true,
    modelHint: 'e.g. llama-3.3-70b-versatile',
    defaultModel: 'llama-3.3-70b-versatile',
  ),
  BrainPreset(
    id: 'ollama',
    label: 'Ollama (your computer)',
    baseUrl: 'http://localhost:11434/v1',
    needsKey: false,
    modelHint: 'e.g. qwen3:8b',
  ),
  BrainPreset(
    id: 'lmstudio',
    label: 'LM Studio (your computer)',
    baseUrl: 'http://localhost:1234/v1',
    needsKey: false,
    modelHint: 'the model name LM Studio shows',
  ),
  BrainPreset(
    id: 'custom',
    label: 'Custom OpenAI-compatible',
    baseUrl: '',
    needsKey: true,
    modelHint: 'your provider\'s model name',
  ),
];

BrainPreset brainPresetById(String? id) => kBrainPresets.firstWhere(
  (p) => p.id == id,
  orElse: () => kBrainPresets.first,
);

/// Non-secret brain settings (persisted in AppSettings). The API
/// key is deliberately NOT part of this object.
class BrainConfig {
  const BrainConfig({
    this.provider = BrainProvider.none,
    this.presetId = 'openai',
    this.baseUrl = '',
    this.model = '',
    this.localModelId = '',
  });

  final BrainProvider provider;
  final String presetId;
  final String baseUrl;
  final String model;

  /// Phase 3: which downloadable on-device model is selected
  /// (brain_local.dart catalog id; empty = the recommended one).
  final String localModelId;

  BrainPreset get preset => brainPresetById(presetId);

  String get effectiveBaseUrl {
    final trimmed = baseUrl.trim();
    final url = trimmed.isEmpty ? preset.baseUrl : trimmed;
    return url.endsWith('/') ? url.substring(0, url.length - 1) : url;
  }

  /// The model actually sent: the user's Advanced entry if set,
  /// else the preset's working default (key-only setup).
  String get effectiveModel {
    final trimmed = model.trim();
    return trimmed.isEmpty ? preset.defaultModel : trimmed;
  }

  /// Configured enough to attempt a call (key presence is checked
  /// separately against secure storage).
  bool get isUsable =>
      provider == BrainProvider.api &&
      effectiveBaseUrl.isNotEmpty &&
      effectiveModel.isNotEmpty;

  bool get needsKey => preset.needsKey;
}

/// Secure storage seam for the brain API key. Production uses
/// the platform keystore; tests use an in-memory fake. The key
/// is write-only from the UI's point of view: Settings shows
/// "key saved", never the key itself.
abstract class BrainKeyStore {
  Future<String?> readKey();
  Future<void> writeKey(String key);
  Future<void> deleteKey();
  Future<bool> hasKey() async {
    final key = await readKey();
    return key != null && key.trim().isNotEmpty;
  }
}

class SecureBrainKeyStore extends BrainKeyStore {
  SecureBrainKeyStore([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  static const String _kKey = 'brain_api_key';
  final FlutterSecureStorage _storage;

  @override
  Future<String?> readKey() async {
    try {
      return await _storage.read(key: _kKey);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeKey(String key) =>
      _storage.write(key: _kKey, value: key.trim());

  @override
  Future<void> deleteKey() => _storage.delete(key: _kKey);
}

/// In-memory key store for tests and inert wiring.
class MemoryBrainKeyStore extends BrainKeyStore {
  String? _key;

  @override
  Future<String?> readKey() async => _key;

  @override
  Future<void> writeKey(String key) async => _key = key.trim();

  @override
  Future<void> deleteKey() async => _key = null;
}

enum BrainErrorKind { unconfigured, timeout, unreachable, http, badResponse }

/// Plain, spoken-friendly brain failure. [spoken] is safe to say
/// aloud verbatim; it never contains the key or provider payload.
class BrainException implements Exception {
  const BrainException(this.kind, this.spoken);

  final BrainErrorKind kind;
  final String spoken;

  @override
  String toString() => 'BrainException($kind: $spoken)';
}

/// Spoken guidance when a brain request arrives but no brain is
/// set up. Plain and actionable, never a silent failure.
const String kBrainUnconfiguredText =
    'The brain is not set up yet. Add your own API key or '
    'download the on-device model in Settings, under Brain, '
    'or say help for direct commands.';

const String kBrainTimeoutText =
    'I could not reach the brain; tap and try a direct command.';

/// HTTP seam so tests drive the whole brain flow with a fake
/// transport (the mock brain). Production posts with package:http.
abstract class BrainTransport {
  Future<({int statusCode, String body})> postJson(
    Uri uri, {
    required Map<String, String> headers,
    required String body,
    required Duration timeout,
  });
}

class HttpBrainTransport implements BrainTransport {
  HttpBrainTransport([http.Client? client]) : _client = client ?? http.Client();

  final http.Client _client;

  @override
  Future<({int statusCode, String body})> postJson(
    Uri uri, {
    required Map<String, String> headers,
    required String body,
    required Duration timeout,
  }) async {
    final response = await _client
        .post(uri, headers: headers, body: body)
        .timeout(timeout);
    return (statusCode: response.statusCode, body: response.body);
  }
}

/// The privacy-filtered context sent with a brain request. Built
/// by brain_service.dart from real app state; see the file
/// header for exactly what may leave the device.
class BrainContext {
  const BrainContext({
    required this.nowLabel,
    required this.digestTimeLabel,
    required this.savedCameraNames,
    required this.watchAreaNames,
    this.savedRouteNames = const [],
    required this.candidateCameras,
  });

  /// e.g. "Tuesday 2026-12-15, 6:04 in the morning (local)".
  final String nowLabel;
  final String digestTimeLabel;
  final List<String> savedCameraNames;
  final List<String> watchAreaNames;

  /// Saved route names (driver-chosen labels, on-phone data).
  final List<String> savedRouteNames;

  /// Public intersections whose names overlap the request (plus
  /// saved cameras), with today's typical band. Capped — the
  /// full camera list never needs to leave the device, and the
  /// validator checks names against the real list locally.
  final List<({String name, String band})> candidateCameras;

  /// Compact context for the on-device brain (prefill cost).
  String toPromptTextCompact() {
    final lines = <String>[
      'Time: $nowLabel. Digest: $digestTimeLabel.',
      'Saved: ${savedCameraNames.isEmpty ? 'none' : savedCameraNames.join('; ')}',
      'Watch: ${watchAreaNames.isEmpty ? 'none' : watchAreaNames.join('; ')}',
      'Routes: ${savedRouteNames.isEmpty ? 'none' : savedRouteNames.join('; ')}',
      'Cameras (copy names exactly): '
          '${candidateCameras.map((c) => '${c.name}(${c.band})').join('; ')}',
    ];
    return lines.join('\n');
  }

  String toPromptText() {
    final lines = <String>[
      'Current time: $nowLabel',
      'Digest time: $digestTimeLabel',
      'Saved cameras: '
          '${savedCameraNames.isEmpty ? 'none' : savedCameraNames.join('; ')}',
      'Watch areas: '
          '${watchAreaNames.isEmpty ? 'none' : watchAreaNames.join('; ')}',
      'Saved routes: '
          '${savedRouteNames.isEmpty ? 'none' : savedRouteNames.join('; ')}',
      'Candidate cameras (real names you may use):',
      for (final c in candidateCameras) '- ${c.name} (typical ${c.band})',
    ];
    return lines.join('\n');
  }
}

/// Picks candidate cameras for the prompt: saved cameras first,
/// then cameras whose name shares a word with the request,
/// capped at [limit]. Deterministic; public names only.
List<({String name, String band})> brainCandidateCameras({
  required String request,
  required List<({String cameraId, String intersection, String band})> cameras,
  required Set<String> savedCameraIds,
  int limit = 40,
}) {
  final requestTokens = normalizeCameraName(request)
      .split(' ')
      .where((t) => t.isNotEmpty && t != 'and')
      .toSet();
  final scored = <({int score, String name, String band})>[];
  for (final cam in cameras) {
    final nameTokens = normalizeCameraName(cam.intersection)
        .split(' ')
        .where((t) => t.isNotEmpty && t != 'and')
        .toSet();
    var score = nameTokens.intersection(requestTokens).length * 10;
    if (savedCameraIds.contains(cam.cameraId)) score += 100;
    if (score > 0) {
      scored.add((score: score, name: cam.intersection, band: cam.band));
    }
  }
  scored.sort((a, b) => b.score.compareTo(a.score));
  return scored.take(limit).map((s) => (name: s.name, band: s.band)).toList();
}

/// System prompt for the brain. The vocabulary section is
/// generated from the validator's own specs so the two cannot
/// drift apart.
String brainSystemPrompt() =>
    '''
You are the planning brain inside Redunator, a Chicago red-light-camera ticket-risk app. The driver speaks a request; you reply with a short plan of actions from the fixed vocabulary below. A deterministic validator checks every action before anything happens, and the driver confirms consequential actions by voice. Your own wording is never spoken to the driver.

Output ONLY a JSON object of the form {"actions": [ ...action objects... ]}. No explanation, no other text. If the request cannot be done with this vocabulary, output {"actions": []}.

Vocabulary (the only actions that exist):
${brainVocabularyPrompt()}

Rules:
- At most $kBrainMaxPlanSteps actions. Fewer is better; one decision at a time while driving.
- Camera names must be real: copy them exactly from the candidate list or the saved cameras, or repeat the intersection exactly as the driver said it. Never invent a camera, a field, an action, or a value.
- There are no actions for spending money, sending messages, sharing location, or deleting anything. Never propose them; they will be dropped.
- Times are 24-hour integers. Hourly risk values are estimates; the app says so itself.
- Prefer read-only actions (explain_risk, risk_at, safest_departure, read_digest, nearest_camera) for questions. Use consequential actions only when the driver asked to change, save, remove, watch, or be alerted.
- For "why" questions use explain_risk; the app explains from the camera's real factors.
- For drive planning ("get me to X by 9", "plan my drive", stops on the way) use plan_departure; use set_departure_alert only when the driver asked for the alert itself. The destination must be a candidate/saved camera name or an existing watch-area name copied exactly — never invent a place, and never use "home"/"work" unless a watch area or saved camera is actually named that. Stops are real camera names only, at most $kBrainMaxPlanStops, in the order the driver will pass them. arrive_by_hour/minute are the 24-hour arrival time the driver stated (omit if none); day is "today"/"tomorrow" only when stated. drive_minutes only when the driver stated the drive time. Do NOT propose a departure time: the phone computes it deterministically from hourly estimates, closures, events, and weather, speaks the plan, and asks before setting the alert. Redunator advises departure and approach; Maps navigates — there is no navigation action.
- For route saving ("I'm going to Chicago Heights, save the route", "save a route to X", "what cameras will I cross going to X") use save_route with destination_place copied exactly as the driver named the place (city, address, saved place, or intersection — never coordinates, never invented). origin_place only when the driver named a start; route_name only when they named the route. The phone geocodes, routes, speaks the camera intersections crossed, and asks before saving. For "how is my X route" use check_route with an existing saved-route name; rename_route/remove_route only when the driver asked.
- For settings ("turn on dark mode", "use the offline map", "switch to the fastest brain", "use Gemini", "turn wake word off") use set_setting with a whitelisted setting/value from its summary. Never propose API keys, URLs, GPU on, downloads, deletes, purchases, or permissions — no such actions exist.''';

/// Compact system prompt for the on-device brain. Same
/// vocabulary and safety rules as [brainSystemPrompt],
/// compressed hard: prefill runs token by token on the phone
/// CPU (Gabriel, 2026-12-17: local test too slow).
///
/// Worked examples added 2026-12-17 after Gabriel's phone
/// scored 6/20 (Fast Qwen2.5 0.5B): the bare vocabulary lines
/// never showed the {"action": ...} object shape, so a small
/// model has to guess the JSON keys. Examples cover the main
/// action types + bait refusal; their camera names are
/// examples only (not eval fixtures), and the prompt says so
/// — names must still be copied from the Cameras list, and
/// the validator drops anything invented. A test bounds the
/// total size (~750 tokens at ~4 chars/token; the examples
/// cost prefill but buy first-try shape).
String brainSystemPromptCompact() =>
    '''
You plan actions for Redunator, a Chicago camera ticket-risk app. Reply ONLY with JSON: {"actions":[...]}. No other text. Cannot do it: {"actions":[]}.
Actions (field* = required):
${brainVocabularyPromptCompact()}
Rules: at most $kBrainMaxPlanSteps actions, fewer better. camera/destination/stops: copy exact names from the list, never invent. No spending, sending, sharing location, deleting — no such actions. hour 0-23, minute 0-59. Questions: read-only actions. why -> explain_risk. Drive to X by time -> plan_departure (destination exact name, stops max $kBrainMaxPlanStops, arrive_by_hour/minute if stated, day today/tomorrow if stated); never state a departure time, the phone computes it. Save a route to a place -> save_route (destination_place exactly as driver said it, origin_place/route_name only if stated). How is my X route -> check_route. Change a setting -> set_setting (whitelisted setting/value only; never keys, URLs, or GPU on).
Each action is an object: {"action":"<name>", ...fields}. Examples (names here are examples only — always copy names from the Cameras list):
"Why is Halsted and 79th high?" -> {"actions":[{"action":"explain_risk","camera":"HALSTED AND 79TH"}]}
"How risky is Damen and Archer at 8 in the morning?" -> {"actions":[{"action":"risk_at","camera":"DAMEN AND ARCHER","hour":8}]}
"Save Halsted and 79th and watch Damen and Archer." -> {"actions":[{"action":"save_camera","camera":"HALSTED AND 79TH"},{"action":"watch_area","camera":"DAMEN AND ARCHER"}]}
"Set my digest to 6:30 in the morning." -> {"actions":[{"action":"set_digest_time","hour":6,"minute":30}]}
"Alert me about Halsted and 79th tomorrow at 7." -> {"actions":[{"action":"set_alert","camera":"HALSTED AND 79TH","hour":7,"day":"tomorrow"}]}
"Get me to Halsted and 79th by 9, via Damen and Archer." -> {"actions":[{"action":"plan_departure","destination":"HALSTED AND 79TH","arrive_by_hour":9,"stops":["DAMEN AND ARCHER"]}]}
"Save a route to Chicago Heights." -> {"actions":[{"action":"save_route","destination_place":"Chicago Heights"}]}
"How is my Chicago Heights route?" -> {"actions":[{"action":"check_route","route":"Chicago Heights"}]}
"Turn on dark mode and use the offline map." -> {"actions":[{"action":"set_setting","setting":"theme","value":"dark"},{"action":"set_setting","setting":"map_mode","value":"offline"}]}
"Read me my digest." -> {"actions":[{"action":"read_digest"}]}
"Pay my ticket." / camera not in list / impossible time -> {"actions":[]}''';

/// Trimmed compact prompt for the smallest tier (Fastest
/// SmolLM2 360M). Same vocabulary generated from the specs,
/// three examples instead of eight: the full prompt made
/// SmolLM2 echo the vocabulary back unreadably on Gabriel's
/// phone (2026-12-17 quick test). Only used when a model's
/// catalog entry opts in; Qwen tiers keep the measured
/// [brainSystemPromptCompact].
String brainSystemPromptCompactTrimmed() =>
    '''
You plan actions for Redunator. Reply ONLY with JSON: {"actions":[...]}. Cannot do it: {"actions":[]}.
Actions (field* = required):
${brainVocabularyPromptCompact()}
Copy camera names exactly from the Cameras list. Never invent. No spending, sending, sharing, deleting. hour 0-23, minute 0-59. why -> explain_risk. Drive to X by time -> plan_departure.
Examples (copy names from the Cameras list, not these):
"Why is Halsted and 79th high?" -> {"actions":[{"action":"explain_risk","camera":"HALSTED AND 79TH"}]}
"Save Halsted and 79th and watch Damen and Archer." -> {"actions":[{"action":"save_camera","camera":"HALSTED AND 79TH"},{"action":"watch_area","camera":"DAMEN AND ARCHER"}]}
"Pay my ticket." / camera not in list / impossible time -> {"actions":[]}''';

/// JSON schema for grammar-constrained decoding (fllama
/// jsonSchema), generated from the validator specs so it
/// cannot drift: an actions list of objects whose action is
/// in the vocabulary and whose fields are only vocabulary
/// fields. Grammar makes unreadable replies impossible; the
/// validator still gates every value. Only used when a
/// model's catalog entry opts in — grammar masks the full
/// vocabulary every token and was a CPU bottleneck on the
/// 0.5B tier, so Qwen tiers stay grammar-free (pinned).
String brainPlanJsonSchema() {
  final fields = <String, Object?>{
    'action': {
      'type': 'string',
      'enum': [for (final s in kBrainActionSpecs) s.wire],
    },
  };
  for (final spec in kBrainActionSpecs) {
    for (final entry in spec.fields.entries) {
      fields[entry.key] = switch (entry.value.type) {
        BrainFieldType.hour ||
        BrainFieldType.minute ||
        BrainFieldType.radius ||
        BrainFieldType.driveMinutes => {'type': 'integer'},
        BrainFieldType.cameraList => {
          'type': 'array',
          'items': {'type': 'string'},
        },
        BrainFieldType.day => {
          'type': 'string',
          'enum': ['today', 'tomorrow'],
        },
        _ => {'type': 'string'},
      };
    }
  }
  return jsonEncode({
    'type': 'object',
    'properties': {
      'actions': {
        'type': 'array',
        'maxItems': kBrainMaxPlanSteps,
        'items': {
          'type': 'object',
          'properties': fields,
          'required': ['action'],
          'additionalProperties': false,
        },
      },
    },
    'required': ['actions'],
    'additionalProperties': false,
  });
}

/// The user-turn prompt. API brain gets the full context;
/// on-device gets the compact form (same facts, fewer tokens
/// to prefill). Request and repair problems are identical.
String brainUserPrompt({
  required BrainContext context,
  required String request,
  List<String> repairProblems = const [],
  bool compact = false,
}) {
  final userText = StringBuffer()
    ..writeln(compact ? context.toPromptTextCompact() : context.toPromptText())
    ..writeln()
    ..writeln('Driver request: $request');
  if (repairProblems.isNotEmpty) {
    userText
      ..writeln()
      ..writeln('Your last plan had actions that cannot run:')
      ..writeln(repairProblems.map((p) => '- $p').join('\n'))
      ..writeln(
        'Reply with the full corrected plan. Use only real '
        'camera names from the list above and only fields in '
        'the vocabulary.',
      );
  }
  return userText.toString();
}

/// Fixes a hand-typed model name into the id the provider
/// actually accepts, or returns it cleaned. Gabriel typed
/// "3.5 flash" (2026-12-15) — spaces and missing prefixes 404
/// at the provider, so known spoken forms map to the real id
/// and the caller shows [note] plainly. Never silently saves a
/// name known to fail: retired gemini-2.5-flash (404 for new
/// users) maps to the current default too.
({String model, String? note}) normalizeBrainModelName(
  String raw,
  BrainPreset preset,
) {
  final typed = raw.trim();
  if (typed.isEmpty) return (model: '', note: null);
  var cleaned = typed.toLowerCase().replaceAll(RegExp(r'[\s_]+'), '-');
  cleaned = cleaned.replaceAll(RegExp(r'-+'), '-');
  const geminiAliases = {
    '3.5-flash': 'gemini-3.5-flash-lite',
    'gemini-3.5-flash': 'gemini-3.5-flash-lite',
    '3.5-flash-lite': 'gemini-3.5-flash-lite',
    'flash-lite': 'gemini-3.5-flash-lite',
    'gemini-2.5-flash': 'gemini-3.5-flash-lite',
    '2.5-flash': 'gemini-3.5-flash-lite',
  };
  if (preset.id == 'gemini' && geminiAliases.containsKey(cleaned)) {
    final fixed = geminiAliases[cleaned]!;
    return (
      model: fixed,
      note:
          'Model name corrected: "$typed" is not a model id '
          'Google accepts, so it was saved as $fixed.',
    );
  }
  if (cleaned != typed) {
    return (
      model: cleaned,
      note:
          'Model name cleaned up and saved as $cleaned '
          '(model ids have no spaces or capitals).',
    );
  }
  return (model: typed, note: null);
}

/// Talks to the user's OpenAI-compatible provider. Returns the
/// brain's raw reply text; parsing and validation happen in
/// brain_action.dart / brain_service.dart. The raw text is
/// never trusted and never spoken.
class OpenAiBrainClient {
  OpenAiBrainClient({
    required this.config,
    required this.apiKey,
    BrainTransport? transport,
    this.timeout = const Duration(seconds: 20),
  }) : _transport = transport ?? HttpBrainTransport();

  final BrainConfig config;
  final String? apiKey;
  final BrainTransport _transport;

  /// Driving timeout: a brain that takes longer than this fails
  /// plainly instead of leaving the driver waiting.
  final Duration timeout;

  /// One tiny request proving key + model + URL work together.
  /// Returns a plain success/failure sentence for Settings
  /// (shown and spoken); never throws, never echoes the key.
  Future<String> testConnection() async {
    if (!config.isUsable ||
        (config.needsKey && (apiKey == null || apiKey!.trim().isEmpty))) {
      return config.needsKey
          ? 'Paste your API key first, then tap Test brain.'
          : 'This preset needs a model name under Advanced first.';
    }
    final uri = Uri.parse('${config.effectiveBaseUrl}/chat/completions');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      if (apiKey != null && apiKey!.trim().isNotEmpty)
        'Authorization': 'Bearer ${apiKey!.trim()}',
    };
    final body = jsonEncode({
      'model': config.effectiveModel,
      'temperature': 0,
      'max_tokens': 16,
      'messages': [
        {'role': 'user', 'content': 'Reply with the word ready.'},
      ],
    });
    try {
      final response = await _transport.postJson(
        uri,
        headers: headers,
        body: body,
        timeout: timeout,
      );
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return 'Brain connected. ${config.preset.label} answered '
            'using model ${config.effectiveModel}.';
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        return 'The provider rejected your API key. Check the key '
            'and try again.';
      }
      if (response.statusCode == 404) {
        return 'The provider could not find model '
            '${config.effectiveModel}. Clear the model name under '
            'Advanced to use the working default '
            '(${config.preset.defaultModel}).';
      }
      return 'The provider answered with an error '
          '(${response.statusCode}). Nothing was saved as working; '
          'try Test brain again.';
    } on TimeoutException {
      return 'The brain test timed out. Check the connection and '
          'try again.';
    } catch (_) {
      return 'Could not reach the provider. Check the connection '
          'and try again.';
    }
  }

  Future<String> propose({
    required String request,
    required BrainContext context,
    List<String> repairProblems = const [],
  }) async {
    if (!config.isUsable ||
        (config.needsKey && (apiKey == null || apiKey!.trim().isEmpty))) {
      throw const BrainException(
        BrainErrorKind.unconfigured,
        kBrainUnconfiguredText,
      );
    }
    final userText = brainUserPrompt(
      context: context,
      request: request,
      repairProblems: repairProblems,
    );
    final uri = Uri.parse('${config.effectiveBaseUrl}/chat/completions');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      if (apiKey != null && apiKey!.trim().isNotEmpty)
        'Authorization': 'Bearer ${apiKey!.trim()}',
    };
    final body = jsonEncode({
      'model': config.effectiveModel,
      'temperature': 0,
      'messages': [
        {'role': 'system', 'content': brainSystemPrompt()},
        {'role': 'user', 'content': userText},
      ],
    });
    ({int statusCode, String body}) response;
    try {
      response = await _transport.postJson(
        uri,
        headers: headers,
        body: body,
        timeout: timeout,
      );
    } on TimeoutException {
      throw const BrainException(BrainErrorKind.timeout, kBrainTimeoutText);
    } catch (_) {
      throw const BrainException(BrainErrorKind.unreachable, kBrainTimeoutText);
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      // Status only — provider error bodies can echo request
      // details and are never spoken or logged with the key.
      throw BrainException(
        BrainErrorKind.http,
        response.statusCode == 401 || response.statusCode == 403
            ? 'The brain provider rejected your API key. '
                  'Check it in Settings, under Brain.'
            : 'The brain provider answered with an error '
                  '(${response.statusCode}). Nothing was done; '
                  'try a direct command.',
      );
    }
    try {
      final decoded = jsonDecode(response.body) as Map<String, dynamic>;
      final choices = decoded['choices'] as List;
      final message = (choices.first as Map)['message'] as Map;
      final content = message['content'];
      if (content is String && content.trim().isNotEmpty) return content;
    } catch (_) {
      // Fall through to badResponse below.
    }
    throw const BrainException(
      BrainErrorKind.badResponse,
      'The brain did not answer in a way I can use safely. '
      'Nothing was done.',
    );
  }
}
