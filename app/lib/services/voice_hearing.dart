// Freda hearing improvements (Gabriel, 2027-01-01): personal
// voice lexicon, ambient noise profiles, privacy-safe
// confidence calibration log, fuzzy echo guard, and
// screen-context biasing phrases.
//
// Privacy shape, by design:
// - The lexicon (mishear -> intended command words) and the
//   calibration log live ONLY on this phone
//   (SharedPreferences). Nothing here uploads, syncs, or
//   leaves the device; there is no network code in this file.
// - The calibration log stores command KIND, confidence
//   BUCKET, ambient profile, outcome, and epoch day only.
//   No transcript, no place names, no GPS, no timestamps
//   finer than a day. Its export is summary counts.
// - The lexicon does store command words the driver said
//   (that is what makes it work), capped and pruned, and it
//   can be cleared wholesale ([VoiceHearingStore.clearAll]).
//
// Pure Dart apart from SharedPreferences in the store, so
// every rule below is unit-tested headless
// (test/voice_hearing_test.dart).
import 'dart:convert';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import 'voice_command_parser.dart';

// ---------------------------------------------------------------------------
// Noise profiles
// ---------------------------------------------------------------------------

/// Ambient-noise bands Freda adapts her repeat-back bar to.
/// Android's pre-speech RMS level is uncalibrated and
/// phone-dependent, so these are relative bands anchored to
/// the long-standing "noisy above 7" line, not decibel
/// claims about the cabin. RMS alone cannot identify a noise
/// SOURCE: [radio] is the loud-and-bursty band (speech/music
/// interference behaves that way; steady road roar does not),
/// not a claim that a radio is on.
enum VoiceNoiseProfile { quiet, road, car, radio }

/// Repeat-back bars for one noise profile.
class VoiceHearingThresholds {
  const VoiceHearingThresholds({
    required this.repeatBackBelow,
    required this.yesBelow,
  });

  /// A state-changing command heard below this confidence is
  /// repeated back for yes/no instead of acted on. Louder
  /// cabins depress recognizer confidence AND raise mishear
  /// risk, so the bar rises with noise. Read-only asks and
  /// stop never repeat back (service policy).
  final double repeatBackBelow;

  /// A bare "yes" below this re-prompts once (second
  /// consecutive yes accepts — the loop escape). This bar
  /// FALLS with noise: single-word confidence runs
  /// systematically low and noise depresses it further, and
  /// a yes Freda cannot hear through is the 2027-01-01 loop.
  final double yesBelow;

  static VoiceHearingThresholds forProfile(VoiceNoiseProfile profile) =>
      switch (profile) {
        // Quiet keeps the original bars exactly
        // (kVoiceLowConfidence / kVoiceYesConfidence).
        VoiceNoiseProfile.quiet => const VoiceHearingThresholds(
          repeatBackBelow: kVoiceLowConfidence,
          yesBelow: kVoiceYesConfidence,
        ),
        VoiceNoiseProfile.road => const VoiceHearingThresholds(
          repeatBackBelow: 0.55,
          yesBelow: kVoiceYesConfidence,
        ),
        // Car keeps the old "noisy" 0.65 bar.
        VoiceNoiseProfile.car => const VoiceHearingThresholds(
          repeatBackBelow: 0.65,
          yesBelow: 0.28,
        ),
        VoiceNoiseProfile.radio => const VoiceHearingThresholds(
          repeatBackBelow: 0.70,
          yesBelow: 0.25,
        ),
      };
}

/// Tracks recent pre-speech RMS samples and auto-selects the
/// current [VoiceNoiseProfile] from their median (one door
/// slam or horn spike must not flip the profile) and spread
/// (bursty = speech-like interference). Samples older than
/// [window] are forgotten, so parking the car returns Freda
/// to quiet on its own.
class VoiceNoiseTracker {
  VoiceNoiseTracker({
    this.window = const Duration(minutes: 3),
    this.maxSamples = 24,
  });

  final Duration window;
  final int maxSamples;
  final List<({double rmsDb, DateTime at})> _samples = [];

  int get sampleCount => _samples.length;

  void addSample(double? rmsDb, {DateTime? at}) {
    if (rmsDb == null || rmsDb.isNaN || rmsDb.isInfinite) return;
    final now = at ?? DateTime.now();
    _samples.add((rmsDb: rmsDb, at: now));
    _prune(now);
  }

  void _prune(DateTime now) {
    _samples.removeWhere((s) => now.difference(s.at) > window);
    while (_samples.length > maxSamples) {
      _samples.removeAt(0);
    }
  }

  /// Median RMS of the retained samples, or null with none.
  double? get medianRmsDb {
    if (_samples.isEmpty) return null;
    final sorted = _samples.map((s) => s.rmsDb).toList()..sort();
    final mid = sorted.length ~/ 2;
    return sorted.length.isOdd
        ? sorted[mid]
        : (sorted[mid - 1] + sorted[mid]) / 2;
  }

  double get _stdDev {
    if (_samples.length < 2) return 0;
    final mean =
        _samples.map((s) => s.rmsDb).reduce((a, b) => a + b) / _samples.length;
    final variance =
        _samples
            .map((s) => (s.rmsDb - mean) * (s.rmsDb - mean))
            .reduce((a, b) => a + b) /
        _samples.length;
    return math.sqrt(variance);
  }

  /// Current profile. No samples (recognizer reports no RMS)
  /// means quiet: the original bars, no adaptation guessed.
  VoiceNoiseProfile profile({DateTime? at}) {
    if (at != null) _prune(at);
    final median = medianRmsDb;
    if (median == null || median <= 1.0) return VoiceNoiseProfile.quiet;
    if (median <= 4.0) return VoiceNoiseProfile.road;
    if (median > 8.0) return VoiceNoiseProfile.radio;
    // Loud band: bursty spread reads as speech/music
    // interference, steady reads as car/road roar.
    if (_stdDev >= 2.0) return VoiceNoiseProfile.radio;
    return VoiceNoiseProfile.car;
  }

  VoiceHearingThresholds thresholds({DateTime? at}) =>
      VoiceHearingThresholds.forProfile(profile(at: at));

  void clear() => _samples.clear();
}

// ---------------------------------------------------------------------------
// Personal voice lexicon
// ---------------------------------------------------------------------------

/// One learned mapping: when the recognizer returns
/// [mishear] (normalized), the driver meant [intended].
/// [count] is how many times the driver confirmed it (yes on
/// a repeat-back, or the same correction again); at
/// [PersonalVoiceLexicon.trustedCount] the mapping is
/// trusted enough to skip repeat-back for that exact phrase.
class VoiceLexiconEntry {
  VoiceLexiconEntry({
    required this.mishear,
    required this.intended,
    required this.count,
    required this.createdAt,
    required this.lastUsedAt,
  });

  final String mishear;
  String intended;
  int count;
  final DateTime createdAt;
  DateTime lastUsedAt;

  bool get trusted => count >= PersonalVoiceLexicon.trustedCount;

  Map<String, dynamic> toJson() => {
    'mishear': mishear,
    'intended': intended,
    'count': count,
    'created_at': createdAt.millisecondsSinceEpoch,
    'last_used_at': lastUsedAt.millisecondsSinceEpoch,
  };

  factory VoiceLexiconEntry.fromJson(Map<String, dynamic> json) =>
      VoiceLexiconEntry(
        mishear: (json['mishear'] ?? '').toString(),
        intended: (json['intended'] ?? '').toString(),
        count: (json['count'] as num? ?? 1).toInt(),
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          (json['created_at'] as num? ?? 0).toInt(),
        ),
        lastUsedAt: DateTime.fromMillisecondsSinceEpoch(
          (json['last_used_at'] as num? ?? 0).toInt(),
        ),
      );
}

/// A lexicon hit: the intended words plus whether the driver
/// has confirmed this mapping enough to skip repeat-back.
class VoiceLexiconHit {
  const VoiceLexiconHit({required this.intended, required this.trusted});
  final String intended;
  final bool trusted;
}

/// On-device mishear -> intended command mapping, learned
/// only from the driver's own repeat-back answers:
///
/// - YES on "I heard: X. Is that right?" teaches X -> X
///   (that exact hearing was right; after two confirmations
///   Freda stops asking about it).
/// - NO, followed by the driver saying the command again,
///   teaches the rejected hearing -> the corrected words.
/// - NO on a command the lexicon produced un-teaches it
///   (count down, removed at zero).
///
/// Safety rails: whole-phrase exact match only (never
/// rewrites part of a sentence or a place name), yes/no/stop
/// are never remapped in either direction, the intended
/// words must parse to a known command, length is capped,
/// the table is capped and pruned by age and use. Nothing
/// is uploaded — persistence is the local store below.
class PersonalVoiceLexicon {
  PersonalVoiceLexicon({
    this.maxEntries = 100,
    this.maxAge = const Duration(days: 180),
  });

  static const int trustedCount = 2;
  static const int maxTokens = 12;
  static const int maxChars = 80;

  final int maxEntries;
  final Duration maxAge;
  final Map<String, VoiceLexiconEntry> _entries = {};

  List<VoiceLexiconEntry> get entries =>
      List.unmodifiable(_entries.values.toList());
  int get length => _entries.length;
  bool get isEmpty => _entries.isEmpty;

  /// Normalized lookup key: wake phrase stripped, same
  /// folding the parser uses, so "Hey Freda, watch my root"
  /// and "watch my root" are the same hearing.
  static String keyFor(String text) {
    final normalized = normalizeVoiceText(text);
    return stripWakePhrase(normalized) ?? normalized;
  }

  static bool _learnable(String mishear, String intended) {
    if (mishear.isEmpty || intended.isEmpty) return false;
    for (final phrase in [mishear, intended]) {
      if (phrase.length > maxChars) return false;
      if (phrase.split(' ').length > maxTokens) return false;
    }
    final mishearKind = parseVoiceCommand(
      mishear,
      awaitingConfirmation: true,
    ).kind;
    final intendedKind = parseVoiceCommand(intended).kind;
    // Confirmations and stop are literal, always: a learned
    // mapping must never manufacture a yes, swallow a no, or
    // turn some other phrase into stop (or stop into
    // something else).
    const blocked = {
      VoiceCommandKind.confirmYes,
      VoiceCommandKind.confirmNo,
      VoiceCommandKind.stop,
    };
    if (blocked.contains(mishearKind) || blocked.contains(intendedKind)) {
      return false;
    }
    // The intended words must be a command Freda knows;
    // learning toward unknown speech teaches nothing.
    if (intendedKind == VoiceCommandKind.unknown) return false;
    return true;
  }

  /// Learns (or reinforces) mishear -> intended. Returns
  /// false when a safety rail refuses the pair.
  bool learn(String mishearText, String intendedText, {DateTime? at}) {
    final mishear = keyFor(mishearText);
    final intended = keyFor(intendedText);
    if (!_learnable(mishear, intended)) return false;
    final now = at ?? DateTime.now();
    final existing = _entries[mishear];
    if (existing != null && existing.intended == intended) {
      existing.count++;
      existing.lastUsedAt = now;
    } else if (existing != null) {
      // Same hearing, new correction: the driver's latest
      // word wins, trust resets — it has to be re-earned.
      existing.intended = intended;
      existing.count = 1;
      existing.lastUsedAt = now;
    } else {
      _entries[mishear] = VoiceLexiconEntry(
        mishear: mishear,
        intended: intended,
        count: 1,
        createdAt: now,
        lastUsedAt: now,
      );
    }
    prune(at: now);
    return true;
  }

  /// The driver said NO to a command this mapping produced:
  /// trust drops, and at zero the mapping is forgotten.
  void recordRejection(String mishearText, {DateTime? at}) {
    final entry = _entries[keyFor(mishearText)];
    if (entry == null) return;
    entry.count--;
    entry.lastUsedAt = at ?? DateTime.now();
    if (entry.count <= 0) _entries.remove(entry.mishear);
  }

  /// Applies the lexicon to one transcript (before parsing).
  /// Null when nothing was learned for this exact phrase.
  /// [touch] updates last-used for pruning; candidate ranking
  /// peeks with touch: false so merely considering an
  /// alternative does not keep a stale mapping alive.
  VoiceLexiconHit? apply(String text, {DateTime? at, bool touch = true}) {
    final entry = _entries[keyFor(text)];
    if (entry == null) return null;
    if (touch) entry.lastUsedAt = at ?? DateTime.now();
    return VoiceLexiconHit(intended: entry.intended, trusted: entry.trusted);
  }

  /// Drops mappings unused past [maxAge], then, over
  /// [maxEntries], the least-confirmed and stalest first.
  void prune({DateTime? at}) {
    final now = at ?? DateTime.now();
    _entries.removeWhere((_, e) => now.difference(e.lastUsedAt) > maxAge);
    if (_entries.length <= maxEntries) return;
    final sorted = _entries.values.toList()
      ..sort((a, b) {
        final byCount = a.count.compareTo(b.count);
        return byCount != 0 ? byCount : a.lastUsedAt.compareTo(b.lastUsedAt);
      });
    for (final entry in sorted.take(_entries.length - maxEntries)) {
      _entries.remove(entry.mishear);
    }
  }

  void clear() => _entries.clear();

  List<Map<String, dynamic>> toJson() =>
      _entries.values.map((e) => e.toJson()).toList();

  /// Tolerant load: damaged entries are skipped, rails are
  /// re-checked, caps re-applied. Merges into any entries
  /// learned before the load finished (higher count wins)
  /// instead of clobbering them.
  void loadJson(Object? raw, {DateTime? at}) {
    if (raw is! List) return;
    for (final item in raw) {
      if (item is! Map) continue;
      final entry = VoiceLexiconEntry.fromJson(item.cast<String, dynamic>());
      final mishear = keyFor(entry.mishear);
      final intended = keyFor(entry.intended);
      if (!_learnable(mishear, intended) || entry.count <= 0) continue;
      final existing = _entries[mishear];
      if (existing == null) {
        _entries[mishear] = VoiceLexiconEntry(
          mishear: mishear,
          intended: intended,
          count: entry.count,
          createdAt: entry.createdAt,
          lastUsedAt: entry.lastUsedAt,
        );
      } else if (existing.intended == intended &&
          entry.count > existing.count) {
        existing.count = entry.count;
      }
    }
    prune(at: at);
  }
}

// ---------------------------------------------------------------------------
// Confidence calibration log (privacy-safe)
// ---------------------------------------------------------------------------

/// Confidence bands, aligned to the repeat-back bars so the
/// summary answers "are the bars right?" directly.
enum VoiceConfidenceBucket { unknown, veryLow, low, middling, high }

VoiceConfidenceBucket voiceConfidenceBucket(double? confidence) {
  if (confidence == null) return VoiceConfidenceBucket.unknown;
  if (confidence < kVoiceYesConfidence) {
    return VoiceConfidenceBucket.veryLow;
  }
  if (confidence < kVoiceLowConfidence) return VoiceConfidenceBucket.low;
  if (confidence < 0.65) return VoiceConfidenceBucket.middling;
  return VoiceConfidenceBucket.high;
}

/// What Freda did with one hearing.
enum VoiceHearingOutcome {
  acted,
  repeatBackAsked,
  confirmed,
  rejected,
  timedOut,
  echoIgnored,
  unknown,
  yesReprompt,
}

/// One calibration record. Deliberately has NO transcript,
/// place, or location field — kind/bucket/ambient/outcome/
/// epoch-day is the whole record, so the log cannot leak
/// what was said or where, even if exported.
class VoiceCalibrationEntry {
  const VoiceCalibrationEntry({
    required this.kind,
    required this.bucket,
    required this.ambient,
    required this.outcome,
    required this.epochDay,
    this.engine = 'android',
  });

  /// VoiceCommandKind name, or a confirmation-kind name for
  /// plan/camera/route decisions.
  final String kind;
  final VoiceConfidenceBucket bucket;

  /// VoiceNoiseProfile name, or 'unknown'.
  final String ambient;
  final VoiceHearingOutcome outcome;

  /// Days since epoch (UTC). Day grain only, on purpose.
  final int epochDay;

  /// Recognizer arm for the Whisper A/B: 'android' | 'whisper'.
  final String engine;

  String get summaryKey =>
      '$engine|$kind|${bucket.name}|$ambient|${outcome.name}';

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'bucket': bucket.name,
    'ambient': ambient,
    'outcome': outcome.name,
    'day': epochDay,
    'engine': engine,
  };

  factory VoiceCalibrationEntry.fromJson(Map<String, dynamic> json) =>
      VoiceCalibrationEntry(
        kind: (json['kind'] ?? 'unknown').toString(),
        bucket: VoiceConfidenceBucket.values.firstWhere(
          (b) => b.name == json['bucket'],
          orElse: () => VoiceConfidenceBucket.unknown,
        ),
        ambient: (json['ambient'] ?? 'unknown').toString(),
        outcome: VoiceHearingOutcome.values.firstWhere(
          (o) => o.name == json['outcome'],
          orElse: () => VoiceHearingOutcome.unknown,
        ),
        epochDay: (json['day'] as num? ?? 0).toInt(),
        engine: (json['engine'] ?? 'android').toString(),
      );
}

/// Capped local calibration log with a counts-only export.
class VoiceCalibrationLog {
  VoiceCalibrationLog({this.maxEntries = 500});

  final int maxEntries;
  final List<VoiceCalibrationEntry> _entries = [];

  List<VoiceCalibrationEntry> get entries => List.unmodifiable(_entries);
  int get length => _entries.length;

  void record({
    required String kind,
    required double? confidence,
    required VoiceNoiseProfile? ambient,
    required VoiceHearingOutcome outcome,
    String engine = 'android',
    DateTime? at,
  }) {
    final now = (at ?? DateTime.now()).toUtc();
    _entries.add(
      VoiceCalibrationEntry(
        kind: kind,
        bucket: voiceConfidenceBucket(confidence),
        ambient: ambient?.name ?? 'unknown',
        outcome: outcome,
        epochDay:
            DateTime.utc(now.year, now.month, now.day).millisecondsSinceEpoch ~/
            Duration.millisecondsPerDay,
        engine: engine,
      ),
    );
    while (_entries.length > maxEntries) {
      _entries.removeAt(0);
    }
  }

  /// Summary counts keyed `kind|bucket|ambient|outcome`,
  /// sorted by key. This is the export: counts only, safe
  /// to share for tuning the bars.
  Map<String, int> summaryCounts() {
    final counts = <String, int>{};
    for (final entry in _entries) {
      counts.update(entry.summaryKey, (n) => n + 1, ifAbsent: () => 1);
    }
    final keys = counts.keys.toList()..sort();
    return {for (final key in keys) key: counts[key]!};
  }

  String exportSummaryJson() =>
      jsonEncode({'total': _entries.length, 'counts': summaryCounts()});

  void clear() => _entries.clear();

  List<Map<String, dynamic>> toJson() =>
      _entries.map((e) => e.toJson()).toList();

  /// Tolerant load; persisted entries go before any recorded
  /// while the load was in flight, cap re-applied.
  void loadJson(Object? raw) {
    if (raw is! List) return;
    final loaded = <VoiceCalibrationEntry>[];
    for (final item in raw) {
      if (item is Map) {
        loaded.add(
          VoiceCalibrationEntry.fromJson(item.cast<String, dynamic>()),
        );
      }
    }
    _entries.insertAll(0, loaded);
    while (_entries.length > maxEntries) {
      _entries.removeAt(0);
    }
  }
}

// ---------------------------------------------------------------------------
// Echo guard
// ---------------------------------------------------------------------------

/// Fuzzy echo guard: is this hearing Freda's own last spoken
/// sentence picked back up by the mic? The old guard needed
/// the hearing to appear verbatim inside the spoken text;
/// recognizers garble echoes too, so this scores fuzzy token
/// overlap (containment of the heard tokens in the spoken
/// tokens, small edit distance allowed on longer words) and
/// only inside a time window after speaking — the same words
/// said by the driver a minute later are a command, not an
/// echo. Short hearings (yes/no/stop/repeat) are never echo,
/// and a repeat-back command the driver just confirmed
/// always bypasses (the question contains the command; that
/// bypass is the apk96 fix and stays).
class VoiceEchoGuard {
  const VoiceEchoGuard({
    this.window = const Duration(seconds: 30),
    this.overlapThreshold = 0.8,
    this.minTokens = 3,
  });

  final Duration window;
  final double overlapThreshold;
  final int minTokens;

  /// Fraction of heard tokens found (fuzzily) in the spoken
  /// text. 0 when either side is empty.
  double tokenOverlap(String heardText, String spokenText) {
    final heard = _tokens(heardText);
    final spoken = _tokens(spokenText);
    if (heard.isEmpty || spoken.isEmpty) return 0;
    final used = List<bool>.filled(spoken.length, false);
    var matched = 0;
    for (final token in heard) {
      for (var i = 0; i < spoken.length; i++) {
        if (!used[i] && _tokenMatches(token, spoken[i])) {
          used[i] = true;
          matched++;
          break;
        }
      }
    }
    return matched / heard.length;
  }

  bool isEcho({
    required String heardText,
    required String lastSpoken,
    required DateTime? spokenAt,
    required DateTime now,
    bool confirmed = false,
  }) {
    if (confirmed) return false;
    if (spokenAt == null || lastSpoken.isEmpty) return false;
    if (now.difference(spokenAt) > window) return false;
    if (_tokens(heardText).length < minTokens) return false;
    return tokenOverlap(heardText, lastSpoken) >= overlapThreshold;
  }

  static List<String> _tokens(String text) =>
      normalizeVoiceText(text).split(' ').where((t) => t.isNotEmpty).toList();

  static bool _tokenMatches(String a, String b) {
    if (a == b) return true;
    final longest = math.max(a.length, b.length);
    if (longest < 5) return false;
    final allowed = longest >= 8 ? 2 : 1;
    return _levenshtein(a, b) <= allowed;
  }

  static int _levenshtein(String a, String b) {
    if ((a.length - b.length).abs() > 2) return 3;
    var prev = List<int>.generate(b.length + 1, (i) => i);
    for (var i = 1; i <= a.length; i++) {
      final cur = List<int>.filled(b.length + 1, 0)..[0] = i;
      for (var j = 1; j <= b.length; j++) {
        final cost = a[i - 1] == b[j - 1] ? 0 : 1;
        cur[j] = [
          cur[j - 1] + 1,
          prev[j] + 1,
          prev[j - 1] + cost,
        ].reduce(math.min);
      }
      prev = cur;
    }
    return prev[b.length];
  }
}

// ---------------------------------------------------------------------------
// Screen-context biasing phrases
// ---------------------------------------------------------------------------

/// What yes/no decision is pending, for biasing. Mirrors the
/// service's confirmation kinds without importing it.
enum VoicePendingDecision { none, yesNo, routeChoice, saferChoice }

/// Screen state the biasing builder reads. Supplied by the
/// UI layer through the service; every field optional so a
/// partial context still biases sensibly.
class VoiceScreenContext {
  const VoiceScreenContext({
    this.currentTab,
    this.pendingDecision = VoicePendingDecision.none,
    this.pendingOptions = const [],
    this.savedRouteNames = const [],
    this.savedCameraNames = const [],
  });

  /// Tab label as the UI names it ('saved', 'map', ...).
  final String? currentTab;
  final VoicePendingDecision pendingDecision;

  /// Route-choice option names, as spoken.
  final List<String> pendingOptions;
  final List<String> savedRouteNames;
  final List<String> savedCameraNames;

  VoiceScreenContext copyWith({
    String? currentTab,
    VoicePendingDecision? pendingDecision,
    List<String>? pendingOptions,
    List<String>? savedRouteNames,
    List<String>? savedCameraNames,
  }) => VoiceScreenContext(
    currentTab: currentTab ?? this.currentTab,
    pendingDecision: pendingDecision ?? this.pendingDecision,
    pendingOptions: pendingOptions ?? this.pendingOptions,
    savedRouteNames: savedRouteNames ?? this.savedRouteNames,
    savedCameraNames: savedCameraNames ?? this.savedCameraNames,
  );
}

/// Engine seam for biasing phrases: the native recognizer
/// (Android 13+ EXTRA_BIASING_STRINGS) consumes these. The
/// Dart side builds and pushes them; an engine that does not
/// implement this simply never receives them.
abstract class VoiceBiasingPhraseSink {
  Future<void> setBiasingPhrases(List<String> phrases, {String? noiseProfile});
}

const List<String> _baseBiasingPhrases = [
  'hey Freda',
  'nearest camera',
  'risk at',
  'safest time to leave',
  'read my digest',
  'report a ticket',
  'report this camera flashing',
  'watch my route',
  'check my route',
  'conditions',
  'traffic on my route',
  'are school zones active',
  'undo that',
  'repeat that',
  'stop',
  'help',
];

/// Builds the biasing phrase list for the recognizer from
/// screen context: pending-decision answers first (the words
/// Freda is waiting for right now), then learned intended
/// phrases, saved routes/cameras, tab-relevant commands,
/// then the base vocabulary. Deduped, length- and
/// count-capped so the native list stays focused.
List<String> buildVoiceBiasingPhrases(
  VoiceScreenContext context, {
  Iterable<String> lexiconPhrases = const [],
  int maxPhrases = 50,
}) {
  final out = <String>[];
  final seen = <String>{};
  void add(String phrase) {
    final cleaned = phrase.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (cleaned.isEmpty || cleaned.length > 64) return;
    if (seen.add(cleaned.toLowerCase())) out.add(cleaned);
  }

  switch (context.pendingDecision) {
    case VoicePendingDecision.yesNo:
      for (final phrase in [
        'yes',
        'yeah',
        'no',
        'cancel',
        'do it',
        'go ahead',
        'stop',
      ]) {
        add(phrase);
      }
    case VoicePendingDecision.routeChoice:
      for (final option in context.pendingOptions.take(10)) {
        add(option);
        add('check my $option route');
      }
      for (final phrase in ['number one', 'number two', 'cancel', 'stop']) {
        add(phrase);
      }
    case VoicePendingDecision.saferChoice:
      for (final phrase in [
        'safer',
        'original',
        'save safer route',
        'keep original route',
        'cancel',
        'stop',
      ]) {
        add(phrase);
      }
    case VoicePendingDecision.none:
      break;
  }

  for (final phrase in lexiconPhrases.take(10)) {
    add(phrase);
  }

  final routes = context.savedRouteNames.take(10).toList();
  for (final route in routes) {
    add(route);
    add('check my $route route');
    add('watch my $route route');
  }
  if ((context.currentTab ?? '').toLowerCase().contains('saved')) {
    for (final route in routes) {
      add('remove my $route route');
      add('rename my $route route');
    }
    add('save a route');
  }
  for (final camera in context.savedCameraNames.take(10)) {
    add('risk at $camera');
  }
  final tab = (context.currentTab ?? '').toLowerCase();
  if (tab.contains('setting')) {
    for (final phrase in [
      'turn on dark mode',
      'turn off dark mode',
      'set my digest',
    ]) {
      add(phrase);
    }
  }

  for (final phrase in _baseBiasingPhrases) {
    add(phrase);
  }
  return out.take(maxPhrases).toList();
}

// ---------------------------------------------------------------------------
// Local store
// ---------------------------------------------------------------------------

/// Owns the lexicon, calibration log, and noise tracker, and
/// persists the first two on-device only (SharedPreferences
/// JSON, same local-first pattern as the brain action log).
/// [persist] is off in tests that do not mock preferences;
/// load/save failures are swallowed — hearing help must
/// never break voice commands.
class VoiceHearingStore {
  VoiceHearingStore({this.persist = true});

  static const String lexiconPrefsKey = 'voice_lexicon_v1';
  static const String calibrationPrefsKey = 'voice_calibration_v1';

  final bool persist;
  final PersonalVoiceLexicon lexicon = PersonalVoiceLexicon();
  final VoiceCalibrationLog calibration = VoiceCalibrationLog();
  final VoiceNoiseTracker noise = VoiceNoiseTracker();

  bool _loaded = false;

  Future<void> load() async {
    if (!persist || _loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final rawLexicon = prefs.getString(lexiconPrefsKey);
      if (rawLexicon != null) lexicon.loadJson(jsonDecode(rawLexicon));
      final rawCalibration = prefs.getString(calibrationPrefsKey);
      if (rawCalibration != null) {
        calibration.loadJson(jsonDecode(rawCalibration));
      }
    } catch (_) {
      // Corrupt or unavailable prefs: start clean, stay local.
    }
  }

  Future<void> save() async {
    if (!persist) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(lexiconPrefsKey, jsonEncode(lexicon.toJson()));
      await prefs.setString(
        calibrationPrefsKey,
        jsonEncode(calibration.toJson()),
      );
    } catch (_) {
      // Best effort; in-memory state still serves this session.
    }
  }

  /// Forgets everything learned/logged, on disk too.
  Future<void> clearAll() async {
    lexicon.clear();
    calibration.clear();
    noise.clear();
    if (!persist) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(lexiconPrefsKey);
      await prefs.remove(calibrationPrefsKey);
    } catch (_) {}
  }
}
