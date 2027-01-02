// Deterministic voice-command parser (Exclusive, 2026-12-15).
//
// Cocoonance philosophy applied to driving: a fixed vocabulary,
// parsed safely, every answer spoken back short. The recognizer
// (Android on-device SpeechRecognizer) produces text; this parser
// is the ONLY thing that turns text into an action, and it only
// ever produces one of the command shapes below. Anything else is
// rejected with spoken guidance — never guessed, never free-form.
//
// Pure Dart, no plugins: fully unit-tested headless
// (test/voice_command_parser_test.dart).

/// The command shapes voice can produce. Nothing else executes.
enum VoiceCommandKind {
  nearestCamera,
  riskAt,
  safestLeave,
  readDigest,
  reportTicket,
  stop,
  repeat,
  help,
  confirmYes,
  confirmNo,

  /// "Undo that" — deterministic, instant, offline. Undoes the
  /// last executed brain action from the local action log
  /// (brain_executor.dart); never wakes the brain.
  undoThat,

  /// A planning/explaining/multi-step request for the AI brain
  /// (Phase 1, 2026-12-15): explicit forms like "plan...",
  /// "why is...", "watch...", "get me...". The brain only
  /// PROPOSES actions from a fixed vocabulary; the validator
  /// and spoken confirmation decide what runs
  /// (brain_action.dart). Deterministic commands above always
  /// win over this — they stay instant and offline.
  brainRequest,
  unknown,
}

class VoiceCommand {
  const VoiceCommand(
    this.kind, {
    this.cameraQuery,
    this.brainRequest,
    this.rawText = '',
  });

  final VoiceCommandKind kind;

  /// For [VoiceCommandKind.riskAt]: the intersection words the
  /// driver said, to fuzzy-match against the real camera list.
  final String? cameraQuery;

  /// For [VoiceCommandKind.brainRequest]: the driver's request
  /// words (wake phrase stripped), handed to the brain.
  final String? brainRequest;

  final String rawText;

  @override
  String toString() => 'VoiceCommand($kind, cameraQuery: $cameraQuery)';
}

/// Wake phrases. Gabriel chose "hey Freda" (2026-12-15,
/// superseding "hey Red" minutes after it landed, and the
/// original "hey Reduna"). Matching is whole-token and
/// requires the hey/okay/ok + freda sequence, so near-misses
/// like "already", "hey read that", "red light camera",
/// "hey fred", or "alfreda" do not wake. "frida" is accepted
/// as a recognizer variant of Freda — whole-token only, so
/// "hey free da" (tokens free/da) does not wake. Freda is a
/// coined-ish name, so false triggers should be rarer than
/// with the common word "red" — see VOICE_COMMANDS.md. The
/// same list is mirrored in the native wake-word listener
/// (VoiceInput.kt) — keep them in sync.
const List<List<String>> kWakePhrases = [
  ['hey', 'freda'],
  ['okay', 'freda'],
  ['ok', 'freda'],
  ['hey', 'frida'],
  ['okay', 'frida'],
  ['ok', 'frida'],
  // Car-noise recognizer variants. The hey/okay/ok prefix is
  // still required, so these do not wake on ordinary speech.
  ['hey', 'freida'],
  ['okay', 'freida'],
  ['ok', 'freida'],
  ['hey', 'fredda'],
  ['okay', 'fredda'],
  ['ok', 'fredda'],
  ['hey', 'freeda'],
  ['okay', 'freeda'],
  ['ok', 'freeda'],
  ['hey', 'frieda'],
  ['okay', 'frieda'],
  ['ok', 'frieda'],
  ['hey', 'free', 'da'],
  ['okay', 'free', 'da'],
  ['ok', 'free', 'da'],
  ['hey', 'fred', 'ah'],
  ['okay', 'fred', 'ah'],
  ['ok', 'fred', 'ah'],
  ['hey', 'free', 'dah'],
  ['okay', 'free', 'dah'],
  ['ok', 'free', 'dah'],
];

/// Normalizes recognizer text for parsing: lowercase, punctuation
/// stripped, ordinal words for street numbers folded to digits
/// ("seventy ninth" -> "79th", "79" -> "79th" handled in matching),
/// and common recognizer spellings folded ("and" stays; "&" -> and).
String normalizeVoiceText(String text) {
  var t = text.toLowerCase().trim();
  t = t.replaceAll('&', ' and ');
  t = t.replaceAll(RegExp(r"[^a-z0-9 ]"), ' ');
  t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
  final tokens = t.split(' ').where((w) => w.isNotEmpty).toList();
  return _foldOrdinals(_foldNoiseMishears(tokens)).join(' ');
}

/// Deterministic folds for common car-noise mishears. Only
/// command-vocabulary words are folded; place names are left
/// alone for the fuzzy camera/route matchers.
List<String> _foldNoiseMishears(List<String> tokens) {
  const sequences = <List<String>, String>{
    ['cam', 'era']: 'camera',
    ['week', 'days']: 'weekdays',
    ['week', 'day']: 'weekday',
    ['re', 'port']: 'report',
    ['die', 'jest']: 'digest',
    ['safe', 'er']: 'safer',
    ['flash', 'in']: 'flashing',
    ['near', 'ist']: 'nearest',
    ['close', 'ist']: 'closest',
    ['near', 'east']: 'nearest',
    ['cam', 'ra']: 'camera',
    ['off', 'line']: 'offline',
    ['goo', 'gle']: 'google',
    ['dark', 'mode']: 'dark mode',
  };
  const words = {
    'camra': 'camera',
    'camerah': 'camera',
    'nearist': 'nearest',
    'closist': 'closest',
    'safeist': 'safest',
    'diegest': 'digest',
    'digist': 'digest',
    'traffick': 'traffic',
    'condishuns': 'conditions',
    'condishions': 'conditions',
    'flashin': 'flashing',
    'wotch': 'watch',
    'wach': 'watch',
    'rroute': 'route',
    'rout': 'route',
    'roote': 'route',
    'weekdaze': 'weekdays',
    'repport': 'report',
    'wether': 'weather',
    'wedder': 'weather',
    'scool': 'school',
    'skool': 'school',
    'camras': 'cameras',
    'cameraz': 'cameras',
    'roots': 'routes',
    'routs': 'routes',
    'weekdais': 'weekdays',
    'flashhing': 'flashing',
    'conditons': 'conditions',
    'trafic': 'traffic',
  };
  final out = <String>[];
  var i = 0;
  while (i < tokens.length) {
    var folded = false;
    for (final entry in sequences.entries) {
      final seq = entry.key;
      if (i + seq.length <= tokens.length &&
          List.generate(
            seq.length,
            (j) => tokens[i + j] == seq[j],
          ).every((e) => e)) {
        out.add(entry.value);
        i += seq.length;
        folded = true;
        break;
      }
    }
    if (folded) continue;
    out.add(words[tokens[i]] ?? tokens[i]);
    i++;
  }
  return out;
}

const Map<String, int> _ones = {
  'first': 1,
  'second': 2,
  'third': 3,
  'fourth': 4,
  'fifth': 5,
  'sixth': 6,
  'seventh': 7,
  'eighth': 8,
  'ninth': 9,
  'tenth': 10,
  'eleventh': 11,
  'twelfth': 12,
  'thirteenth': 13,
  'fourteenth': 14,
  'fifteenth': 15,
  'sixteenth': 16,
  'seventeenth': 17,
  'eighteenth': 18,
  'nineteenth': 19,
  'twentieth': 20,
  'thirtieth': 30,
  'fortieth': 40,
  'fiftieth': 50,
  'sixtieth': 60,
  'seventieth': 70,
  'eightieth': 80,
  'ninetieth': 90,
  'hundredth': 100,
};

const Map<String, int> _tens = {
  'twenty': 20,
  'thirty': 30,
  'forty': 40,
  'fifty': 50,
  'sixty': 60,
  'seventy': 70,
  'eighty': 80,
  'ninety': 90,
};

String _ordinalSuffix(int n) {
  if (n % 100 >= 11 && n % 100 <= 13) return 'th';
  switch (n % 10) {
    case 1:
      return 'st';
    case 2:
      return 'nd';
    case 3:
      return 'rd';
    default:
      return 'th';
  }
}

/// "seventy ninth" -> "79th"; "one hundred fifteenth" -> "115th".
List<String> _foldOrdinals(List<String> tokens) {
  final out = <String>[];
  var i = 0;
  while (i < tokens.length) {
    // hundred forms: "one hundred fifteenth", "hundred and fifteenth"
    if (i + 2 < tokens.length &&
        tokens[i] == 'one' &&
        tokens[i + 1] == 'hundred' &&
        _ones.containsKey(tokens[i + 2]) &&
        _ones[tokens[i + 2]]! < 100) {
      final n = 100 + _ones[tokens[i + 2]]!;
      out.add('$n${_ordinalSuffix(n)}');
      i += 3;
      continue;
    }
    if (i + 1 < tokens.length &&
        _tens.containsKey(tokens[i]) &&
        _ones.containsKey(tokens[i + 1]) &&
        _ones[tokens[i + 1]]! < 10) {
      final n = _tens[tokens[i]]! + _ones[tokens[i + 1]]!;
      out.add('$n${_ordinalSuffix(n)}');
      i += 2;
      continue;
    }
    final single = _ones[tokens[i]];
    if (single != null) {
      out.add('$single${_ordinalSuffix(single)}');
      i++;
      continue;
    }
    out.add(tokens[i]);
    i++;
  }
  return out;
}

/// True when [normalized] starts with a wake phrase. Returns the
/// remainder (the command after the wake phrase, possibly empty),
/// or null when there is no wake phrase.
String? stripWakePhrase(String normalized) {
  final tokens = normalized.split(' ').where((w) => w.isNotEmpty).toList();
  for (final phrase in kWakePhrases) {
    if (tokens.length >= phrase.length &&
        List.generate(
          phrase.length,
          (i) => tokens[i] == phrase[i],
        ).every((e) => e)) {
      return tokens.sublist(phrase.length).join(' ');
    }
  }
  return null;
}

/// True when the wake phrase appears anywhere (wake-word listener
/// sessions can include a false start before the phrase).
bool containsWakePhrase(String normalized) {
  final tokens = normalized.split(' ').where((w) => w.isNotEmpty).toList();
  for (final phrase in kWakePhrases) {
    for (var start = 0; start + phrase.length <= tokens.length; start++) {
      var match = true;
      for (var i = 0; i < phrase.length; i++) {
        if (tokens[start + i] != phrase[i]) {
          match = false;
          break;
        }
      }
      if (match) return true;
    }
  }
  return false;
}

const Set<String> _filler = {'please', 'um', 'uh', 'hey', 'okay', 'ok'};

/// One recognizer alternative with Android's confidence
/// (0..1, or null when the recognizer reports none / -1).
class VoiceTranscriptCandidate {
  const VoiceTranscriptCandidate(this.text, {this.confidence});
  final String text;
  final double? confidence;
}

/// Below this, Freda repeats back what she heard and asks
/// yes/no instead of acting on a guess (stop always acts).
const double kVoiceLowConfidence = 0.45;

/// A bare "yes" gets its own, lower bar. Android confidence
/// for a single short word runs systematically low, and the
/// noisy-car bar (0.65) meant Freda asked "did I hear that
/// right?", Gabriel said yes, and she answered she had not
/// heard yes clearly enough — then looped (2027-01-01).
/// Below this a first yes re-prompts once; a second
/// consecutive yes, or two recognizer alternatives agreeing
/// on yes, is accepted (see voice_command_service).
const double kVoiceYesConfidence = 0.30;

/// Picks the alternative most likely to be a real command:
/// a known command shape beats unknown speech even when the
/// recognizer ranked it second (car noise often ranks a
/// garble first); confidence breaks ties. [isDirect] lets
/// the service count direct brain commands as known.
/// [transform] rewrites a hearing before it is judged (the
/// personal voice lexicon, voice_hearing.dart): a learned
/// mishear ranks as the command the driver meant. The
/// returned candidate keeps the recognizer's original text
/// and confidence; the caller applies the transform again
/// to the winner.
VoiceTranscriptCandidate chooseVoiceTranscript(
  List<VoiceTranscriptCandidate> candidates, {
  bool awaitingConfirmation = false,
  bool Function(String text)? isDirect,
  String Function(String text)? transform,
}) {
  VoiceTranscriptCandidate? best;
  var bestScore = -1.0;
  for (var i = 0; i < candidates.length; i++) {
    final c = candidates[i];
    if (c.text.trim().isEmpty) continue;
    final judged = transform?.call(c.text) ?? c.text;
    final kind = parseVoiceCommand(
      judged,
      awaitingConfirmation: awaitingConfirmation,
    ).kind;
    final direct = isDirect?.call(judged) ?? false;
    // Specificity tiers: a yes/no/stop answer while confirming
    // beats everything; a deterministic or direct command beats
    // a generic brain request, which beats unknown speech. Car
    // noise often ranks a long garble (parsed as a brain
    // request) above the short real command.
    final tier = switch (kind) {
      VoiceCommandKind.confirmYes ||
      VoiceCommandKind.confirmNo ||
      VoiceCommandKind.stop => 3.0,
      VoiceCommandKind.unknown => direct ? 2.0 : 0.0,
      VoiceCommandKind.brainRequest => direct ? 2.0 : 1.0,
      _ => 2.0,
    };
    final score = tier * 2.0 + (c.confidence ?? 0.5).clamp(0.0, 1.0) - i * 0.01;
    if (score > bestScore) {
      bestScore = score;
      best = c;
    }
  }
  return best ?? const VoiceTranscriptCandidate('');
}

/// Parses one recognizer transcript into a command. Wake prefix is
/// stripped if present. [awaitingConfirmation] enables bare
/// yes/no answers (the "did you mean…?" flow).
VoiceCommand parseVoiceCommand(
  String transcript, {
  bool awaitingConfirmation = false,
}) {
  var text = normalizeVoiceText(transcript);
  final stripped = stripWakePhrase(text);
  if (stripped != null) text = stripped;
  final raw = transcript;
  if (text.isEmpty) {
    return VoiceCommand(VoiceCommandKind.unknown, rawText: raw);
  }
  final tokens = text.split(' ');

  bool has(String word) => tokens.contains(word);
  bool hasPhrase(List<String> phrase) {
    for (var s = 0; s + phrase.length <= tokens.length; s++) {
      var ok = true;
      for (var i = 0; i < phrase.length; i++) {
        if (tokens[s + i] != phrase[i]) {
          ok = false;
          break;
        }
      }
      if (ok) return true;
    }
    return false;
  }

  if (awaitingConfirmation) {
    // No first: "do not" / "don't" carry no bare "no" token,
    // and a mixed "yes no" must never execute.
    if (tokens.length <= 4 &&
        (hasPhrase(['do', 'not']) ||
            hasPhrase(['don', 't']) ||
            tokens.any(
              (t) => const {
                'no',
                'nope',
                'nah',
                'wrong',
                'cancel',
                'negative',
                'never',
              }.contains(t),
            ))) {
      return VoiceCommand(VoiceCommandKind.confirmNo, rawText: raw);
    }
    if (tokens.length <= 4 &&
        (hasPhrase(['do', 'it']) ||
            hasPhrase(['go', 'ahead']) ||
            hasPhrase(['uh', 'huh']) ||
            hasPhrase(['that', 's', 'right']) ||
            tokens.any(
              (t) => const {
                'yes',
                'yeah',
                'yea',
                'yep',
                'yup',
                'yas',
                'yess',
                'sure',
                'ok',
                'okay',
                'correct',
                'right',
                'affirmative',
              }.contains(t),
            ))) {
      return VoiceCommand(VoiceCommandKind.confirmYes, rawText: raw);
    }
  }

  // Undo is deterministic and instant — it must never wake the
  // brain. Short forms only; a longer sentence containing "undo"
  // is a brain request or unknown, never a guessed undo.
  if (text == 'undo' ||
      text == 'undo that' ||
      text == 'undo it' ||
      text == 'take that back' ||
      hasPhrase(['undo', 'that']) && tokens.length <= 4) {
    return VoiceCommand(VoiceCommandKind.undoThat, rawText: raw);
  }
  // Explicit brain forms ("plan...", "why is...", "watch...",
  // "save State and 79th", "set my digest...", "stop watching
  // ...") go to the brain. Verb-led only, so no canonical
  // deterministic phrase matches them: "nearest camera", "risk
  // at...", "read my digest", "safest time to leave", "help",
  // and plain "stop" all keep their instant offline behavior
  // below. This sits before those checks because broad
  // deterministic words would otherwise swallow brain forms
  // ("digest" in "set my digest", "stop" in "stop watching",
  // "help" in "help me plan"), and before the bare-intersection
  // risk query, which would swallow "save state and 79th".
  if (isExplicitBrainRequest(tokens)) {
    return VoiceCommand(
      VoiceCommandKind.brainRequest,
      brainRequest: text,
      rawText: raw,
    );
  }
  // Stop/quiet first: barge-in must win over everything, and a
  // clipped "top" (the tail of "stop" while speech is playing)
  // counts — Cocoonance learned this the same way.
  if (has('stop') || has('quiet') || has('silence') || text == 'top') {
    return VoiceCommand(VoiceCommandKind.stop, rawText: raw);
  }
  if (has('repeat') ||
      hasPhrase(['say', 'that', 'again']) ||
      hasPhrase(['what', 'was', 'that'])) {
    return VoiceCommand(VoiceCommandKind.repeat, rawText: raw);
  }
  if (has('help') ||
      hasPhrase(['what', 'can', 'i', 'say']) ||
      hasPhrase(['what', 'can', 'you', 'do'])) {
    return VoiceCommand(VoiceCommandKind.help, rawText: raw);
  }
  if ((has('report') || has('got')) && has('ticket')) {
    return VoiceCommand(VoiceCommandKind.reportTicket, rawText: raw);
  }
  if (has('digest') ||
      hasPhrase(['morning', 'report']) ||
      hasPhrase(['read', 'my', 'report'])) {
    return VoiceCommand(VoiceCommandKind.readDigest, rawText: raw);
  }
  if (hasPhrase(['safest', 'time']) ||
      hasPhrase(['when', 'should', 'i', 'leave']) ||
      hasPhrase(['best', 'time', 'to', 'leave']) ||
      (has('safest') && has('leave'))) {
    return VoiceCommand(VoiceCommandKind.safestLeave, rawText: raw);
  }
  if (has('nearest') ||
      hasPhrase(['closest', 'camera']) ||
      hasPhrase(['camera', 'near', 'me']) ||
      hasPhrase(['any', 'cameras', 'near'])) {
    return VoiceCommand(VoiceCommandKind.nearestCamera, rawText: raw);
  }

  // Risk at <intersection>: "risk at state and 79th",
  // "how bad is cicero and i 55", "what about columbus and
  // illinois", "state and 79th" bare.
  final query = _extractCameraQuery(tokens);
  if (query != null && query.isNotEmpty) {
    return VoiceCommand(
      VoiceCommandKind.riskAt,
      cameraQuery: query,
      rawText: raw,
    );
  }

  return VoiceCommand(VoiceCommandKind.unknown, rawText: raw);
}

String? _extractCameraQuery(List<String> tokens) {
  const leadIns = <List<String>>[
    ['risk', 'at'],
    ['risk', 'for'],
    ['how', 'bad', 'is'],
    ['how', 'is'],
    ['what', 'about'],
    ['check'],
    ['camera', 'at'],
    ['tickets', 'at'],
  ];
  for (final lead in leadIns) {
    if (tokens.length > lead.length &&
        List.generate(
          lead.length,
          (i) => tokens[i] == lead[i],
        ).every((e) => e)) {
      final rest = tokens
          .sublist(lead.length)
          .where((t) => !_filler.contains(t))
          .join(' ')
          .trim();
      return rest.isEmpty ? null : rest;
    }
  }
  // Bare intersection: "<street> and <street>" with nothing else
  // command-like. Two to five tokens, contains "and", no verbs we
  // recognize as other commands.
  if (tokens.contains('and') && tokens.length >= 3 && tokens.length <= 6) {
    const blocked = {
      'risk',
      'nearest',
      'digest',
      'ticket',
      'leave',
      'help',
      'stop',
      'repeat',
      'safest',
      'report',
    };
    if (!tokens.any(blocked.contains)) {
      return tokens.where((t) => !_filler.contains(t)).join(' ');
    }
  }
  return null;
}

/// One fuzzy-match candidate against the real camera list.
class CameraMatch {
  const CameraMatch({
    required this.cameraId,
    required this.intersection,
    required this.score,
  });
  final String cameraId;
  final String intersection;

  /// 0..1, higher is closer.
  final double score;
}

/// Normalizes a camera/intersection name for matching: same folding
/// as voice text, plus street-type words dropped and bare numbers
/// given ordinal suffixes ("79" -> "79th", "i 55" -> "i55").
String normalizeCameraName(String name) {
  var t = normalizeVoiceText(name);
  t = t.replaceAll(RegExp(r'\bi (\d+)\b'), r'i$1');
  const drop = {
    'street',
    'st',
    'avenue',
    'ave',
    'boulevard',
    'blvd',
    'drive',
    'dr',
    'road',
    'rd',
    'place',
    'pl',
    'court',
    'ct',
    'lane',
    'ln',
    'parkway',
    'pkwy',
    'highway',
    'hwy',
    'the',
  };
  final tokens = t
      .split(' ')
      .where((w) => w.isNotEmpty)
      .map((w) {
        final n = int.tryParse(w);
        if (n != null && n >= 1 && n <= 200) return '$n${_ordinalSuffix(n)}';
        return w;
      })
      .where((w) => !drop.contains(w));
  return tokens.join(' ');
}

int _levenshtein(String a, String b) {
  if (a == b) return 0;
  if (a.isEmpty) return b.length;
  if (b.isEmpty) return a.length;
  var prev = List<int>.generate(b.length + 1, (i) => i);
  for (var i = 1; i <= a.length; i++) {
    final cur = List<int>.filled(b.length + 1, 0)..[0] = i;
    for (var j = 1; j <= b.length; j++) {
      final cost = a[i - 1] == b[j - 1] ? 0 : 1;
      cur[j] = [
        cur[j - 1] + 1,
        prev[j] + 1,
        prev[j - 1] + cost,
      ].reduce((x, y) => x < y ? x : y);
    }
    prev = cur;
  }
  return prev[b.length];
}

/// Phonetic folds recognizers commonly produce for Chicago street
/// names: soft c heard as s ("Cicero" -> "sisero"), ph as f.
String _phoneticFold(String token) =>
    token.replaceAll('ci', 'si').replaceAll('ce', 'se').replaceAll('ph', 'f');

double _tokenScore(String queryToken, String nameToken) {
  if (queryToken == nameToken) return 1;
  if (_phoneticFold(queryToken) == _phoneticFold(nameToken)) return 0.95;
  // Recognizer near-misses: "state" vs "stait", "cicero" vs
  // "sissero" — distance on phonetically folded tokens.
  final dist = _levenshtein(
    _phoneticFold(queryToken),
    _phoneticFold(nameToken),
  );
  final maxLen = queryToken.length > nameToken.length
      ? queryToken.length
      : nameToken.length;
  if (maxLen == 0) return 0;
  final sim = 1 - dist / maxLen;
  return sim >= 0.72 ? sim : 0;
}

/// Fuzzy-matches a spoken intersection against the real camera
/// list. Returns candidates sorted best-first. The caller decides:
/// a clear winner answers directly; a close call asks "did you
/// mean…?"; no candidate rejects with guidance. Never guesses
/// silently — that decision lives in the service, with thresholds
/// exported here so tests pin them.
List<CameraMatch> matchCameras(
  String query,
  Iterable<({String cameraId, String intersection})> cameras, {
  int limit = 3,
  double floor = kCameraMatchFloor,
}) {
  final qTokens = normalizeCameraName(query)
      .split(' ')
      .where((t) => t.isNotEmpty && t != 'and')
      .toList();
  if (qTokens.isEmpty) return const [];
  final matches = <CameraMatch>[];
  for (final cam in cameras) {
    final nTokens = normalizeCameraName(cam.intersection)
        .split(' ')
        .where((t) => t.isNotEmpty && t != 'and')
        .toList();
    if (nTokens.isEmpty) continue;
    var total = 0.0;
    for (final qt in qTokens) {
      var best = 0.0;
      for (final nt in nTokens) {
        final s = _tokenScore(qt, nt);
        if (s > best) best = s;
      }
      total += best;
    }
    // Coverage of the query, lightly penalized when the camera name
    // has extra unmatched street words (a different intersection
    // sharing one street).
    var score = total / qTokens.length;
    if (nTokens.length > qTokens.length) {
      score *= 1 - 0.06 * (nTokens.length - qTokens.length);
    }
    if (score >= floor) {
      matches.add(
        CameraMatch(
          cameraId: cam.cameraId,
          intersection: cam.intersection,
          score: score,
        ),
      );
    }
  }
  matches.sort((a, b) => b.score.compareTo(a.score));
  return matches.take(limit).toList();
}

/// Below this, a camera is not a candidate at all.
const double kCameraMatchFloor = 0.55;

/// At or above this, with a clear margin over the runner-up, the
/// match answers directly without asking.
const double kCameraMatchConfident = 0.85;

/// Required margin over the second candidate for a direct answer.
const double kCameraMatchMargin = 0.12;

/// Explicit brain-request forms: planning, explaining, watching,
/// saving, reminding, multi-step asks. Anything matching these
/// wakes the brain (when configured); everything else keeps the
/// deterministic path. Deliberately verb-led so ordinary speech
/// and deterministic commands are not captured: "how bad is..."
/// and "what about..." stay deterministic risk queries, and
/// "play some music" stays unknown.
bool isExplicitBrainRequest(List<String> tokens) {
  if (tokens.isEmpty) return false;
  // Any route/root mention is a route ask for the direct
  // parser / brain — never a camera risk query. Without
  // this, "what about my West Pullman route" and "how bad
  // is my route" were swallowed by the risk-at extractor
  // below (Gabriel, 2026-12-27). "root" is the recognizer's
  // usual mishear of "route".
  if (tokens.contains('route') ||
      tokens.contains('routes') ||
      tokens.contains('root') ||
      tokens.contains('roots')) {
    return true;
  }
  bool startsWith(List<String> phrase) =>
      tokens.length >= phrase.length &&
      List.generate(
        phrase.length,
        (i) => tokens[i] == phrase[i],
      ).every((e) => e);
  bool containsPhrase(List<String> phrase) {
    for (var s = 0; s + phrase.length <= tokens.length; s++) {
      var ok = true;
      for (var i = 0; i < phrase.length; i++) {
        if (tokens[s + i] != phrase[i]) {
          ok = false;
          break;
        }
      }
      if (ok) return true;
    }
    return false;
  }

  const leadIns = <List<String>>[
    ['plan'],
    ['why'],
    ['watch'],
    ['get', 'me'],
    ['set', 'up'],
    ['setup'],
    ['remind', 'me'],
    ['alert', 'me'],
    ['wake', 'me'],
    ['save'],
    ['remove'],
    ['unsave'],
    ['stop', 'watching'],
    ['explain'],
    ['change', 'my', 'digest'],
    ['set', 'my', 'digest'],
    ['move', 'my', 'digest'],
    ['set', 'the', 'digest'],
    ['add'],
    ['take'],
    ['help', 'me'],
    ['what', 'should', 'i'],
    ['how', 'can', 'i'],
    ['how', 'do', 'i'],
    ['keep', 'an', 'eye'],
    // Phase 2 departure planning forms. Verb-led and distinct
    // from every canonical deterministic phrase: "safest time
    // to leave" / "when should i leave" / "best time to leave"
    // stay deterministic (pinned by tests) — none of these
    // lead-ins match them.
    ['get', 'me', 'to'],
    ['take', 'me', 'to'],
    ['drive', 'me', 'to'],
    ['plan', 'my', 'drive'],
    ['when', 'do', 'i', 'need', 'to', 'leave'],
    ['what', 'time', 'do', 'i', 'need', 'to', 'leave'],
    ['when', 'should', 'i', 'head'],
    ['set', 'a', 'departure'],
    ['departure', 'alert'],
    // Route saving forms.
    ['save', 'a', 'route'],
    ['save', 'the', 'route'],
    ['save', 'my', 'route'],
    ['plan', 'a', 'route'],
    ['check', 'my'],
    ['rename', 'my'],
    ['remove', 'my'],
    ['how', 'is', 'my'],
    ['how', 's', 'my'],
    ['turn', 'on'],
    ['turn', 'off'],
    ['switch', 'to'],
    ['use', 'the'],
    ['use', 'dark'],
    ['use', 'light'],
    ['set', 'the', 'theme'],
    ['change', 'the', 'theme'],
    ['dark', 'mode'],
    ['light', 'mode'],
    // Live conditions / camera status / camera reports / route
    // watch. Verb/topic-led so canonical phrases stay
    // deterministic: "report a ticket" is NOT here (it keeps its
    // instant screen-open below), and bare intersections still
    // answer risk directly.
    ['conditions'],
    ['weather'],
    ['traffic'],
    ['school', 'zone'],
    ['school', 'zones'],
    ['camera', 'status'],
    ['report', 'a', 'camera'],
    ['report', 'the', 'camera'],
    ['report', 'a', 'new', 'camera'],
    // Deictic reports (Gabriel, apk92): "report this camera
    // flashing" resolves to the nearest camera on-device.
    // "report a ticket" is deliberately NOT here — it keeps
    // its instant screen-open below.
    ['report', 'this', 'camera'],
    ['report', 'that', 'camera'],
    ['report', 'this', 'one'],
    ['report', 'that', 'one'],
    ['this', 'camera'],
    ['that', 'camera'],
    ['new', 'camera'],
    ['camera', 'is'],
    ['how', 'is', 'the', 'weather'],
    ['how', 'is', 'the', 'traffic'],
    ['how', 'are', 'conditions'],
    ['what', 'are', 'conditions'],
    ['are', 'school', 'zones'],
    ['is', 'the', 'camera'],
    ['any', 'traffic'],
    ['any', 'school', 'zones'],
    ['check', 'conditions'],
    ['check', 'traffic'],
    ['check', 'weather'],
    ['check', 'camera', 'status'],
    ['stop', 'watching', 'my'],
  ];
  if (leadIns.any(startsWith)) return true;
  // "report this flashing camera": status word between the
  // deictic and "camera".
  if (tokens.length >= 4 &&
      tokens.first == 'report' &&
      (tokens[1] == 'this' || tokens[1] == 'that') &&
      tokens.contains('camera')) {
    return true;
  }
  // "can you save...", "could you watch...", "I want you to
  // plan..." — only when a brain verb follows, so "can you hear
  // me" and "I need the nearest camera" are not captured.
  const brainVerbs = {
    'plan',
    'watch',
    'save',
    'remove',
    'set',
    'remind',
    'alert',
    'explain',
    'add',
    'take',
    'get',
    'keep',
    'stop',
    'change',
    'move',
    'drive',
  };
  if (tokens.length > 2 &&
      (startsWith(['can', 'you']) || startsWith(['could', 'you'])) &&
      (brainVerbs.contains(tokens[2]) ||
          isExplicitBrainRequest(tokens.sublist(2)))) {
    return true;
  }
  if (tokens.length > 4 &&
      (startsWith(['i', 'want', 'you', 'to']) ||
          startsWith(['i', 'need', 'you', 'to'])) &&
      brainVerbs.contains(tokens[4])) {
    return true;
  }
  // "Freda, plan my morning" style: the verb can follow a filler
  // word, but only within the first three tokens.
  if (tokens.length > 1 &&
      const {'please', 'freda', 'frida'}.contains(tokens.first) &&
      isExplicitBrainRequest(tokens.sublist(1))) {
    return true;
  }
  return containsPhrase(['plan', 'my']) ||
      containsPhrase(['watch', 'for']) ||
      containsPhrase(['keep', 'an', 'eye', 'on']) ||
      // Phase 2: "...arrive by 9", "i need to leave by 8",
      // "leave for work by 9", "set a departure alert".
      // None of these phrases occur in a canonical
      // deterministic command.
      containsPhrase(['arrive', 'by']) ||
      containsPhrase(['need', 'to', 'leave']) ||
      containsPhrase(['leave', 'for']) ||
      containsPhrase(['departure', 'alert']) ||
      containsPhrase(['save', 'the', 'route']) ||
      containsPhrase(['save', 'a', 'route']) ||
      containsPhrase(['route', 'to']) ||
      containsPhrase(['going', 'to']) ||
      containsPhrase(['dark', 'mode']) ||
      containsPhrase(['offline', 'map']) ||
      containsPhrase(['google', 'map']) ||
      // Conditions/report forms mid-sentence: "how bad is
      // traffic on my route", "is there a new camera at ...",
      // "the camera at ... is flashing" (report, not risk).
      containsPhrase(['conditions', 'on']) ||
      containsPhrase(['traffic', 'on']) ||
      containsPhrase(['weather', 'on']) ||
      containsPhrase(['school', 'zone']) ||
      containsPhrase(['school', 'zones']) ||
      containsPhrase(['camera', 'status']) ||
      containsPhrase(['new', 'camera']) ||
      containsPhrase(['report', 'this', 'camera']) ||
      containsPhrase(['report', 'that', 'camera']) ||
      containsPhrase(['this', 'camera', 'is']) ||
      containsPhrase(['that', 'camera', 'is']) ||
      containsPhrase(['camera', 'is', 'flashing']) ||
      containsPhrase(['camera', 'is', 'out']) ||
      containsPhrase(['is', 'flashing']) ||
      containsPhrase(['is', 'out', 'of', 'service']);
}

/// Spoken guidance for an unrecognized command. Short, driving-safe.
const String kVoiceHelpText =
    'You can say: nearest camera. Risk at State and 79th. '
    'Safest time to leave. Read my digest. Report a ticket. '
    'Conditions. Traffic on my route. Are school zones active. '
    'Camera status at State and 79th. '
    'Report the camera at State and 79th is flashing. '
    'Or report this camera flashing. '
    'Watch my route at 7 on weekdays. '
    'Undo that. Repeat that. Or stop. '
    'With the brain set up, you can also ask me to plan, '
    'like: plan my morning, get me to State and 79th by 9, '
    'I advise departure and approach; Maps does the navigation.';

const String kVoiceUnknownText =
    'I did not catch a command. Say help to hear what you can say.';
