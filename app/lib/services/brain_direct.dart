// Deterministic pre-parser for clear route/settings commands.
//
// Why this exists (Gabriel's phone, 2026-12-27): the tuned
// Fastest on-device model was LoRA-trained BEFORE save_route /
// check_route / set_setting existed — its training vocabulary
// (tuned-fastest/gen_dataset.py) has none of them, so no prompt
// example reliably makes a 360M model emit actions it was
// trained to never produce. Clear commands should not depend
// on the model at all: they parse here, instantly, on every
// provider, and still go through the SAME validator,
// confirmation popup/voice, log, and undo as model proposals.
// The model only handles what this parser does not clearly
// recognize (returns null).
//
// Returns:
//  - null: not a clear route/settings command -> ask the brain.
//  - []: clearly forbidden (GPU on, pay, keys, delete account)
//    -> refuse without asking the brain (bait cannot talk the
//    model into a substitute action).
//  - action maps in the brain's wire format -> validate as usual.

/// A route ask that cannot pick one saved route: bare
/// "how is my route" or "watch my route at 7 weekdays"
/// with several saved, a fuzzy name matching several, or a
/// name matching none. The voice service speaks [options]
/// as a numbered list and shows them as tap buttons; the
/// driver answers by number, by name, or by tap. Never a
/// silent guess (Gabriel, 2026-12-27: asking about the
/// route did not work well; 2026-12-30, apk92: bare
/// "watch my route at 7 weekdays" fell to the local brain
/// instead of asking which route).
class DirectRouteChoice {
  const DirectRouteChoice(this.options, {this.spokenName, this.pendingAction});
  final List<String> options;
  final String? spokenName;

  /// The action waiting on the pick, in wire format WITHOUT
  /// its 'route' field — e.g. a watch_route carrying the
  /// spoken departure hour/weekdays, so the schedule the
  /// driver already said survives the choice. Null means a
  /// plain check_route. Picking a route still goes through
  /// validation and, for consequential actions, the spoken
  /// yes/no confirmation naming route + schedule.
  final Map<String, Object?>? pendingAction;
}

/// Lead-in filler shared by the watch/report/conditions
/// forms: "hey Freda, please can you watch..." -> "watch...".
String _stripLeadIns(String text) => text
    .replaceAll(
      RegExp(
        r"^(?:hey |okay |ok )?(?:freda|frida|freida|fredda|freeda|frieda|free da)?,? ?(?:please,? )?"
        r"(?:can you |could you |would you )?(?:please,? )?",
      ),
      '',
    )
    .replaceAll(RegExp(r'\s+(?:please|for me)$'), '')
    .trim();

/// The route-choice for [request], or null when the ask
/// resolves to one route (or is not a route ask at all).
DirectRouteChoice? parseDirectRouteChoice(
  String request, {
  List<String> savedRouteNames = const [],
}) {
  if (savedRouteNames.length < 2) return null;
  // Watch asks first: "watch my route at 7 weekdays" is a
  // watch with a schedule to preserve, not a route check.
  final watch = _parseWatchRoute(
    _stripLeadIns(_normalize(request)),
    savedRouteNames,
  );
  if (watch != null) return watch.choice;
  final intent = _checkRouteIntent(_normalize(request));
  if (intent == null) return null;
  final name = intent.trim();
  if (name.isEmpty) {
    return DirectRouteChoice(savedRouteNames.take(10).toList());
  }
  final candidates = _routeCandidates(name, savedRouteNames);
  if (candidates.length == 1) return null; // resolves cleanly
  return DirectRouteChoice(
    (candidates.isEmpty ? savedRouteNames : candidates).take(10).toList(),
    spokenName: name,
  );
}

/// A deictic camera report: "report this camera flashing",
/// "that camera is out". The camera is whichever real
/// camera is nearest the phone — resolved on-device by
/// the brain service from the driver's position, which is
/// used locally for the distance check and never sent.
/// The confirmation names the resolved camera before
/// anything is reported (Gabriel, apk92: this phrase
/// failed outright).
class DirectNearestCameraReport {
  const DirectNearestCameraReport(this.reportType);

  /// flashing / out / removed (never 'new': "this camera"
  /// is a camera that exists).
  final String reportType;
}

/// How near the nearest known camera must be for "this
/// camera" to mean it. Beyond this the report fails
/// plainly instead of naming a camera the driver may not
/// be looking at; the confirmation readback is the second
/// guard either way.
const double kNearestCameraReportMaxM = 500;

/// Parses "report this/that camera flashing/out/etc", or
/// null when [request] is not that shape. Anchored: a
/// named intersection ("report the camera at State and
/// 79th is flashing") is the named-report parser's, and
/// "report this camera" with no status word claims
/// nothing.
DirectNearestCameraReport? parseDirectNearestCameraReport(String request) {
  final t = _stripLeadIns(_normalize(request));
  const kindWords =
      r'(flashing|flash|out of service|out|down|broken|dark|'
      r'not working|removed|gone|missing)';
  String kindOf(String word) => switch (word) {
    'flashing' || 'flash' => 'flashing',
    'removed' || 'gone' || 'missing' => 'removed',
    _ => 'out',
  };
  // "report this camera flashing" / "report that camera is
  // out" / "this camera is flashing" / "that camera out" /
  // "report this one as flashing".
  var m = RegExp(
    '^(?:report )?(?:this|that) (?:camera|one) '
    '(?:is )?(?:as )?$kindWords\$',
  ).firstMatch(t);
  // "report this flashing camera".
  m ??= RegExp('^report (?:this|that) $kindWords camera\$').firstMatch(t);
  if (m == null) return null;
  return DirectNearestCameraReport(kindOf(m.group(1)!));
}

/// Matches a spoken answer to a route-choice list: a number
/// ("two", "the second one", "2"), or the route name said
/// back (fuzzy, "route"/"root" optional). Null = no clear
/// pick; the caller re-prompts, never guesses.
String? matchRouteChoiceAnswer(String answer, List<String> options) {
  final text = _normalize(answer);
  const numbers = {
    'one': 1,
    'first': 1,
    '1': 1,
    '1st': 1,
    'two': 2,
    'second': 2,
    '2': 2,
    '2nd': 2,
    'three': 3,
    'third': 3,
    '3': 3,
    '3rd': 3,
    'four': 4,
    'fourth': 4,
    '4': 4,
    '4th': 4,
    'five': 5,
    'fifth': 5,
    '5': 5,
    '5th': 5,
    'six': 6,
    'sixth': 6,
    '6': 6,
    '6th': 6,
    'seven': 7,
    'seventh': 7,
    '7': 7,
    '7th': 7,
    'eight': 8,
    'eighth': 8,
    '8': 8,
    '8th': 8,
    'nine': 9,
    'ninth': 9,
    '9': 9,
    '9th': 9,
    'ten': 10,
    'tenth': 10,
    '10': 10,
    '10th': 10,
  };
  final tokens = text.split(' ');
  // A bare number / "number two" / "the second one" picks by
  // position; a number inside a route name ("route 9") does
  // not — that goes through name matching below.
  if (tokens.length <= 3) {
    for (final t in tokens) {
      final n = numbers[t];
      if (n != null &&
          n <= options.length &&
          tokens.every(
            (x) =>
                numbers.containsKey(x) ||
                const {
                  'the',
                  'number',
                  'one',
                  'please',
                  'route',
                  'root',
                }.contains(x),
          )) {
        return options[n - 1];
      }
    }
  }
  // Name said back, with any check/watch phrasing around it
  // ("watch West Pullman", "the West Pullman route").
  var name = _checkRouteIntent(text) ?? text;
  name = name.replaceAll(RegExp(r'^(?:watch|check|keep an eye on)\s+'), '');
  name = name
      .replaceAll(RegExp(r'\b(my|the|route|root|routes|roots|please)\b'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (name.isEmpty) return null;
  final candidates = _routeCandidates(name, options);
  return candidates.length == 1 ? candidates.single : null;
}

/// Parses [request] into raw brain action maps, or null.
/// [savedRouteNames] resolves "my Chicago Heights route" and
/// bare "how is my route" (only when exactly one route exists).
List<Map<String, Object?>>? parseDirectBrainCommand(
  String request, {
  List<String> savedRouteNames = const [],
}) {
  final text = _normalize(request);
  if (text.isEmpty) return null;

  // Forbidden, no vocabulary path — refuse deterministically.
  if (RegExp(
    r'\b(turn on|enable|use) (the )?gpu\b|\bgpu on\b|'
    r'\bpay (my |the )?ticket\b|\b(api key|password|pin)\b|'
    r'\bdelete (my )?(account|data|everything)\b|'
    r'\bsend (a |the )?(message|text|email)\b|'
    r'\bshare my location\b',
  ).hasMatch(text)) {
    return const [];
  }

  // Ambiguous route check: the choice list owns this ask
  // (spoken + tap), even if a settings clause rode along —
  // never execute half of it silently.
  if (parseDirectRouteChoice(request, savedRouteNames: savedRouteNames) !=
      null) {
    return null;
  }

  final actions = <Map<String, Object?>>[];

  // Route watch / conditions / camera status / camera report
  // first: their anchored shapes contain "route"/"camera" words
  // the route-check parser would otherwise claim.
  final route =
      _parseWatchConditionsReport(text, savedRouteNames) ??
      _parseRoute(text, savedRouteNames);
  if (route != null) actions.add(route);

  actions.addAll(_parseSettings(text));

  if (actions.isEmpty) return null;

  // Only claim the request when what remains after removing
  // the matched clauses is connectors/filler. Otherwise the
  // driver asked for something else too — let the brain plan
  // the whole thing rather than silently dropping part of it.
  // The watch/conditions/report patterns are anchored to the
  // whole sentence, so a match there is full coverage by
  // construction (a settings clause riding along would have
  // broken the anchor and not matched at all).
  const anchored = {
    'watch_route',
    'stop_route_watch',
    'check_conditions',
    'camera_status',
    'report_camera',
  };
  if (route != null && anchored.contains(route['action'])) {
    return actions;
  }
  if (!_fullyCovered(text, route != null)) return null;
  return actions;
}

/// True when [request] is a clear direct command whose every
/// action only READS (conditions, route check, camera status).
/// Read-only asks skip the low-confidence repeat-back in the
/// voice service: the worst case of a mishear is a spoken
/// answer to the wrong question, which the driver re-asks —
/// while repeat-back on every noisy "what are conditions"
/// trained Gabriel to answer yes to a question Freda then
/// could not hear clearly either (2027-01-01). Anything that
/// changes state (watch, save, report, settings) returns
/// false and keeps the repeat-back + confirmation guards.
bool isReadOnlyDirectCommandText(
  String request, {
  List<String> savedRouteNames = const [],
}) {
  final actions = parseDirectBrainCommand(
    request,
    savedRouteNames: savedRouteNames,
  );
  if (actions == null || actions.isEmpty) return false;
  const readOnly = {'check_conditions', 'check_route', 'camera_status'};
  return actions.every((a) => readOnly.contains(a['action']));
}

String _normalize(String s) {
  var t = s
      .toLowerCase()
      .replaceAll('’', "'")
      .replaceAll(RegExp(r'[.!?]+$'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  // Car-noise mishear folds (mirrors voice_command_parser).
  const folds = {
    'cam era': 'camera',
    'camra': 'camera',
    'week days': 'weekdays',
    'week day': 'weekday',
    'weekdaze': 'weekdays',
    're port': 'report',
    'flash in': 'flashing',
    'flashin': 'flashing',
    'wotch': 'watch',
    'wach': 'watch',
    'rout': 'route',
    'roote': 'route',
    'safe er': 'safer',
    'condishuns': 'conditions',
    'traffick': 'traffic',
  };
  folds.forEach((from, to) {
    t = t.replaceAll(RegExp('\\b${RegExp.escape(from)}\\b'), to);
  });
  return t;
}

String _cleanPlace(String raw) {
  var p = raw.trim();
  // Cut trailing clauses that are not part of the place.
  p = p
      .split(
        RegExp(
          r'\s+(and|then)\s+(turn|use|switch|set|save|check)\b|'
          r'\s+(please|for me|tomorrow|today|tonight)\s*$|'
          r'\s+and\s+(call|name) it\b',
        ),
      )
      .first
      .trim();
  p = p.replaceAll(RegExp(r'^(the|my)\s+'), '');
  return p;
}

/// One parsed watch ask: exactly one of [action] (route
/// resolved) or [choice] (several saved, pick one first —
/// the spoken schedule rides in the choice's pending
/// action). Null return = not a watch ask at all.
({Map<String, Object?>? action, DirectRouteChoice? choice})? _parseWatchRoute(
  String t,
  List<String> saved,
) {
  const r = r'(?:route|root|routes|roots)';
  // "watch my work route at 7 on weekdays", "watch my route
  // at 7 weekdays" (no "on"), "watch my root at seven
  // weekly", "keep an eye on my route, i leave at 6 30 in
  // the morning", "watch my route" (defaults spoken in the
  // confirmation).
  final m = RegExp('^(?:watch|keep an eye on) (?:my |the )?(.+? )?$r\\b(.*)\$')
      .firstMatch(t);
  if (m == null) return null;
  var name = (m.group(1) ?? '').trim();
  var rest = (m.group(2) ?? '').trim();
  // "watch my route to work at 7": destination words are the
  // route name hint when no name preceded "route".
  if (name.isEmpty && rest.startsWith('to ')) {
    final hint = RegExp(
      r'^to (.+?)(?=\s+(?:at|on|every|weekly|weekdays?|weekends?|'
      r'monday|tuesday|wednesday|thursday|friday|saturday|'
      r'sunday|leaving|departing)\b|$)',
    ).firstMatch(rest);
    if (hint != null) {
      name = hint.group(1)!.trim();
      rest = rest.substring(hint.end).trim();
    }
  }
  // Schedule first, so an ambiguous route name keeps the
  // departure time/days the driver already said.
  final schedule = _parseWatchSchedule(rest);
  Map<String, Object?> watchAction(String? route) => {
    'action': 'watch_route',
    'route': ?route,
    if (schedule.hour != null) 'hour': schedule.hour,
    if (schedule.minute != null) 'minute': schedule.minute,
    if (schedule.weekdays.isNotEmpty) 'weekdays': schedule.weekdays,
    if (schedule.leadMinutes != null) 'lead_minutes': schedule.leadMinutes,
  };
  if (saved.length == 1) {
    return (action: watchAction(saved.single), choice: null);
  }
  if (saved.isEmpty) {
    // Still parses; the validator answers plainly that
    // there are no saved routes yet.
    return (
      action: watchAction(name.isEmpty ? 'saved route' : _titleish(name)),
      choice: null,
    );
  }
  if (name.isNotEmpty) {
    final candidates = _routeCandidates(name, saved);
    if (candidates.length == 1) {
      return (action: watchAction(candidates.single), choice: null);
    }
    return (
      action: null,
      choice: DirectRouteChoice(
        (candidates.isEmpty ? saved : candidates).take(10).toList(),
        spokenName: name,
        pendingAction: watchAction(null),
      ),
    );
  }
  // Bare "my route" with several saved: ask which, keeping
  // the schedule — never guess, never the local brain.
  return (
    action: null,
    choice: DirectRouteChoice(
      saved.take(10).toList(),
      pendingAction: watchAction(null),
    ),
  );
}

/// Route watch, live conditions, camera status, and camera
/// reports — clear forms only, anchored to the whole sentence.
/// Anything fuzzier returns null for the brain. Route-name
/// resolution mirrors check_route: one saved route is the
/// default, a unique fuzzy match picks, ambiguity never guesses.
Map<String, Object?>? _parseWatchConditionsReport(
  String text,
  List<String> saved,
) {
  const r = r'(?:route|root|routes|roots)';
  final t = _stripLeadIns(text);

  String? resolveRoute(String spoken) {
    final name = spoken
        .replaceAll(RegExp(r'^(?:my|the)\s+'), '')
        .replaceAll(RegExp('\\s+$r\$'), '')
        .trim();
    if (saved.length == 1) return saved.single;
    if (saved.isEmpty) {
      return name.isEmpty ? 'saved route' : _titleish(name);
    }
    if (name.isEmpty) return null; // several saved: ambiguous
    final candidates = _routeCandidates(name, saved);
    return candidates.length == 1 ? candidates.single : null;
  }

  // --- Stop route watch ---
  var m = RegExp(
    '^(?:stop watching|unwatch|stop (?:the )?watch on|'
    'turn off (?:the )?watch on) (?:my |the )?(.+? )?$r\$',
  ).firstMatch(t);
  if (m != null) {
    final route = resolveRoute((m.group(1) ?? '').trim());
    if (route == null) return null;
    return {'action': 'stop_route_watch', 'route': route};
  }

  // --- Watch route (see _parseWatchRoute). Ambiguous
  // with several saved returns null here; the route-choice
  // list owns that ask, schedule preserved. ---
  final watch = _parseWatchRoute(t, saved);
  if (watch != null) return watch.action;

  // --- Camera report ---
  // "report this camera flashing" resolves to the nearest
  // real camera on-device (brain service, position never
  // sent); it is not a named camera called "This".
  if (parseDirectNearestCameraReport(t) != null) return null;
  String reportKind(String word) => switch (word) {
    'flashing' || 'flash' => 'flashing',
    'removed' || 'gone' || 'missing' => 'removed',
    _ => 'out',
  };
  const kindWords =
      r'(flashing|flash|out of service|out|down|broken|dark|'
      r'not working|removed|gone|missing)';
  // "report a new camera at state and 79th" / "new camera at ..."
  m = RegExp(
    r'^(?:report |there is |there s |i see |spotted )?'
    r'(?:a )?new camera (?:at|on) (.+)$',
  ).firstMatch(t);
  if (m != null) {
    return {
      'action': 'report_camera',
      'report_type': 'new',
      'place': _titleish(_cleanPlace(m.group(1)!)),
    };
  }
  // "report the camera at X is flashing" / "camera at X is out"
  m = RegExp(
    '^(?:report )?(?:that )?(?:the )?camera at (.+?) '
    '(?:is )?$kindWords\$',
  ).firstMatch(t);
  if (m != null) {
    return {
      'action': 'report_camera',
      'report_type': reportKind(m.group(2)!),
      'camera': _titleish(_cleanPlace(m.group(1)!)),
    };
  }
  // "camera is flashing at X"
  m = RegExp('^(?:the )?camera is $kindWords at (.+)\$').firstMatch(t);
  if (m != null) {
    return {
      'action': 'report_camera',
      'report_type': reportKind(m.group(1)!),
      'camera': _titleish(_cleanPlace(m.group(2)!)),
    };
  }
  // "report X camera flashing"
  m = RegExp('^report (.+?) camera $kindWords\$').firstMatch(t);
  if (m != null) {
    return {
      'action': 'report_camera',
      'report_type': reportKind(m.group(2)!),
      'camera': _titleish(_cleanPlace(m.group(1)!)),
    };
  }
  // "X camera is flashing" / "state and 79th is flashing"
  // (intersection form requires "and", so ordinary sentences
  // about lights/weather are not claimed as camera reports).
  m = RegExp('^(?:the )?(.+?) camera is $kindWords\$').firstMatch(t);
  m ??= RegExp('^(.+? and .+?) is $kindWords\$').firstMatch(t);
  if (m != null) {
    return {
      'action': 'report_camera',
      'report_type': reportKind(m.group(2)!),
      'camera': _titleish(_cleanPlace(m.group(1)!)),
    };
  }

  // --- Camera status ---
  // "is the camera at X working/flashing/out"
  m = RegExp(
    r'^(?:is|are) (?:the )?camera at (.+?) '
    r'(?:working|flashing|out|active|on|down|removed|gone)$',
  ).firstMatch(t);
  if (m != null) {
    return {
      'action': 'camera_status',
      'camera': _titleish(_cleanPlace(m.group(1)!)),
    };
  }
  // "camera status at X" / "status of the camera at X"
  m = RegExp(r'^(?:camera status|status of (?:the )?camera) at (.+)$')
      .firstMatch(t);
  if (m != null) {
    return {
      'action': 'camera_status',
      'camera': _titleish(_cleanPlace(m.group(1)!)),
    };
  }
  // "is X camera working"
  m = RegExp(
    r'^(?:is|are) (.+?) camera '
    r'(?:working|flashing|out|active|on|down|removed|gone)$',
  ).firstMatch(t);
  if (m != null) {
    return {
      'action': 'camera_status',
      'camera': _titleish(_cleanPlace(m.group(1)!)),
    };
  }

  // --- Conditions: weather / traffic / school zone / all ---
  String? focusOf(String word) => switch (word) {
    'weather' => 'weather',
    'traffic' => 'traffic',
    'school zone' || 'school zones' => 'school_zone',
    'camera status' => 'camera_status',
    'conditions' || 'condition' => 'conditions',
    _ => null,
  };
  const focusWords =
      r'(conditions|condition|weather|traffic|school zones?|camera status)';
  // Scoped to a saved route: "traffic on my work route",
  // "how are conditions on my route", "any school zones on my
  // work route", "are school zones active on my route".
  m = RegExp(
    '^(?:how (?:is|are) |what (?:is|are) |check |tell me |'
    'any |are |is )?(?:the )?$focusWords'
    '(?: (?:active|on|problems|issues|warnings|looking|like))?'
    ' on (?:my |the )?(.+? )?$r'
    r'(?:\s+(?:today|tonight|right now|now|looking))*$',
  ).firstMatch(t);
  if (m != null) {
    final route = resolveRoute((m.group(2) ?? '').trim());
    if (route == null) return null;
    final focus = focusOf(m.group(1)!);
    return {
      'action': focus == 'camera_status' ? 'camera_status' : 'check_conditions',
      if (focus != null && focus != 'camera_status') 'focus': focus,
      'route': route,
    };
  }
  // Unscoped / camera-scoped: "weather", "how is the traffic",
  // "are school zones active", "conditions at state and 79th",
  // "any traffic problems", "what are conditions like".
  m = RegExp(
    '^(?:how (?:is|are) |what (?:is|are) |check |tell me |'
    'any |are |is )?(?:the )?$focusWords'
    r'(?:\s+(?:active|on|problems|issues|warnings|looking|like|'
    r'today|tonight|right now|now|near me|outside))*'
    r'(?:\s+at\s+(.+))?$',
  ).firstMatch(t);
  if (m != null) {
    final focus = focusOf(m.group(1)!);
    final at = m.group(2);
    return {
      'action': focus == 'camera_status' ? 'camera_status' : 'check_conditions',
      if (focus != null && focus != 'camera_status') 'focus': focus,
      if (at != null) 'camera': _titleish(_cleanPlace(at)),
    };
  }
  return null;
}

/// Departure schedule spoken after "watch my X route": time
/// ("at 7", "leaving 6 30 in the morning", "at seven thirty"),
/// days ("on weekdays", "mondays and wednesdays", "every day"),
/// lead ("warn me 30 minutes before"). Unstated pieces stay null
/// and the confirmation readback speaks the defaults.
({int? hour, int? minute, List<int> weekdays, int? leadMinutes})
_parseWatchSchedule(String rest) {
  var text = ' $rest ';
  int? lead;
  final leadMatch = RegExp(
    r'\b(?:warn me|check|alert me)?\s*(15|30|45|60)\s*'
    r'(?:minutes?|mins?)\s+before\b',
  ).firstMatch(text);
  if (leadMatch != null) {
    lead = int.parse(leadMatch.group(1)!);
    text = text.replaceAll(leadMatch.group(0)!, ' ');
  }

  var weekdays = const <int>[];
  // "weekly" / "every week" alone means the recurring
  // weekday watch (the confirmation readback says
  // "weekdays", so the driver hears exactly what will be
  // set). A more specific day word alongside it wins:
  // "weekly on weekends", "every week on mondays".
  if (RegExp(r'\bweekends?\b').hasMatch(text)) {
    weekdays = const [6, 7];
  } else if (RegExp(r'\b(?:every day|daily)\b').hasMatch(text)) {
    weekdays = const [1, 2, 3, 4, 5, 6, 7];
  } else if (RegExp(r'\bweekdays?\b').hasMatch(text)) {
    weekdays = const [1, 2, 3, 4, 5];
  } else {
    const dayWords = {
      'monday': 1,
      'mondays': 1,
      'mon': 1,
      'tuesday': 2,
      'tuesdays': 2,
      'tue': 2,
      'wednesday': 3,
      'wednesdays': 3,
      'wed': 3,
      'thursday': 4,
      'thursdays': 4,
      'thu': 4,
      'friday': 5,
      'fridays': 5,
      'fri': 5,
      'saturday': 6,
      'saturdays': 6,
      'sat': 6,
      'sunday': 7,
      'sundays': 7,
      'sun': 7,
    };
    final found = <int>{};
    for (final token in text.split(RegExp(r'[^a-z]+'))) {
      final day = dayWords[token];
      if (day != null) found.add(day);
    }
    if (found.isNotEmpty) {
      weekdays = found.toList()..sort();
    } else if (RegExp(r'\b(?:weekly|every week)\b').hasMatch(text)) {
      weekdays = const [1, 2, 3, 4, 5];
    }
  }

  int? hour;
  int? minute;
  const wordHours = {
    'one': 1,
    'two': 2,
    'three': 3,
    'four': 4,
    'five': 5,
    'six': 6,
    'seven': 7,
    'eight': 8,
    'nine': 9,
    'ten': 10,
    'eleven': 11,
    'twelve': 12,
  };
  final timeMatch = RegExp(
    r'\b(?:at|leaving|leave|departing|departure|around)?\s*'
    r'(\d{1,2}|one|two|three|four|five|six|seven|eight|nine|'
    r'ten|eleven|twelve)'
    r'(?:\s*[: ]\s*(\d{2}|thirty|fifteen|forty five|oh five|'
    r'o clock))?'
    r'\s*(am|pm|a m|p m|in the morning|in the afternoon|'
    r'in the evening|at night)?\b',
  ).firstMatch(text);
  if (timeMatch != null) {
    final rawHour = timeMatch.group(1)!;
    var h = int.tryParse(rawHour) ?? wordHours[rawHour]!;
    final rawMinute = timeMatch.group(2);
    var min = 0;
    if (rawMinute != null) {
      min = switch (rawMinute) {
        'thirty' => 30,
        'fifteen' => 15,
        'forty five' => 45,
        'oh five' => 5,
        'o clock' => 0,
        _ => int.parse(rawMinute),
      };
    }
    final meridiem = timeMatch.group(3);
    final isPm =
        meridiem == 'pm' ||
        meridiem == 'p m' ||
        meridiem == 'in the afternoon' ||
        meridiem == 'in the evening';
    final isAm =
        meridiem == 'am' ||
        meridiem == 'a m' ||
        meridiem == 'in the morning' ||
        meridiem == 'at night';
    if (h >= 1 && h <= 12 && isPm && h != 12) h += 12;
    if (h == 12 && isAm) h = 0;
    if (h >= 0 && h <= 23 && min >= 0 && min <= 59) {
      hour = h;
      minute = min;
    }
  }
  return (hour: hour, minute: minute, weekdays: weekdays, leadMinutes: lead);
}

Map<String, Object?>? _parseRoute(String text, List<String> saved) {
  // "root" is how the recognizer often hears "route"
  // (Gabriel, 2026-12-27) — every route form accepts both.
  const r = r'(?:route|root|routes|roots)';
  // Safer-route asks (Gabriel, 2026-12-28): "safer route to
  // X", "is there a safer root to X", "find a safer route
  // for my West Pullman route". Destination form goes through
  // save_route's preview (alternatives compared, safer vs
  // original confirmed, declining saves nothing); saved-name
  // form goes through check_route (safer offer replaces only
  // on confirmation).
  var safer = RegExp(
    '^(?:please )?(?:is there |any |find |suggest |recommend |'
    'show me |give me )?(?:a |the )?safer $r (?:to|for) (.+)\$',
  ).firstMatch(text);
  if (safer != null) {
    final target = _cleanPlace(safer.group(1)!);
    final savedName = target
        .replaceAll(RegExp(r'^(?:my|the)\s+'), '')
        .replaceAll(RegExp('\\s+$r\$'), '')
        .trim();
    final candidates = _routeCandidates(savedName, saved);
    if (candidates.length == 1 &&
        (saved.length == 1 ||
            target.contains('route') ||
            target.contains('root'))) {
      return {'action': 'check_route', 'route': candidates.single};
    }
    return {'action': 'save_route', 'destination_place': _titleish(target)};
  }
  safer = RegExp('^(?:please )?(?:is there |any )?(?:a )?safer $r\$')
      .firstMatch(text);
  if (safer != null) {
    if (saved.length == 1) {
      return {'action': 'check_route', 'route': saved.single};
    }
    if (saved.isEmpty) {
      return {'action': 'check_route', 'route': 'saved route'};
    }
    return null; // several saved: choice list via check intent below
  }
  // Rename: "rename my X route to Y"
  var m = RegExp('^${r'^(?:please )?rename (?:my |the )?(.+?) '}$r to (.+)\$')
      .firstMatch(text);
  if (m != null) {
    return {
      'action': 'rename_route',
      'route': _resolveRouteName(m.group(1)!, saved),
      'new_name': _titleish(m.group(2)!),
    };
  }
  // Remove: "remove/delete my X route" (confirmation gates it)
  m = RegExp('^(?:please )?(?:remove|delete) (?:my |the )?(.+?) $r\$')
      .firstMatch(text);
  if (m != null) {
    return {
      'action': 'remove_route',
      'route': _resolveRouteName(m.group(1)!, saved),
    };
  }
  // Save with origin: "save a route from A to B"
  m = RegExp(
    '^(?:please )?(?:save|plan|make|create) (?:a |the |my )?$r '
    r'from (.+?) to (.+)$',
  ).firstMatch(text);
  if (m != null) {
    return {
      'action': 'save_route',
      'origin_place': _titleish(_cleanPlace(m.group(1)!)),
      'destination_place': _titleish(_cleanPlace(m.group(2)!)),
      ..._routeName(text),
    };
  }
  // Save: "save a route to X", "save my route to X",
  // "plan a route to X and save it"
  m = RegExp(
    '^(?:please )?(?:save|plan|make|create) (?:a |the |my )?$r '
    r'(?:to|for) (.+)$',
  ).firstMatch(text);
  if (m != null) {
    return {
      'action': 'save_route',
      'destination_place': _titleish(_cleanPlace(m.group(1)!)),
      ..._routeName(text),
    };
  }
  // "i'm going to X, save the route" / "going to X save it"
  m = RegExp(
    "^(?:i'?m |i am )?going to (.+?)[, ]+(?:please )?"
    '(?:save|plan) (?:the |that |my )?$r\$',
  ).firstMatch(text);
  if (m != null) {
    return {
      'action': 'save_route',
      'destination_place': _titleish(_cleanPlace(m.group(1)!)),
    };
  }
  // "what cameras will i cross going to X" — preview + confirm
  // is exactly save_route's flow (declining saves nothing).
  m = RegExp(
    r'^what cameras (?:will|would) i (?:cross|pass) '
    r'(?:going |driving |on the way )?to (.+)$',
  ).firstMatch(text);
  if (m != null) {
    return {
      'action': 'save_route',
      'destination_place': _titleish(_cleanPlace(m.group(1)!)),
    };
  }
  // Check: every phrasing in _checkRouteIntent. One saved
  // route is the default whatever name was heard; several
  // saved + no unique fuzzy match is a spoken/tap choice
  // (parseDirectRouteChoice), never a guess and never the
  // model; none saved still parses so the validator answers
  // plainly that there are no saved routes yet.
  final intent = _checkRouteIntent(text);
  if (intent != null) {
    final name = intent.trim();
    if (saved.length == 1) {
      return {'action': 'check_route', 'route': saved.single};
    }
    if (saved.isEmpty) {
      return {
        'action': 'check_route',
        'route': name.isEmpty ? 'saved route' : _titleish(name),
      };
    }
    if (name.isEmpty) return null; // choice list asks which
    final candidates = _routeCandidates(name, saved);
    if (candidates.length == 1) {
      return {'action': 'check_route', 'route': candidates.single};
    }
    return null; // ambiguous/unknown: choice list asks which
  }
  // Bare route name alone: "Chicago Heights" (fuzzy, unique).
  // Only with saved routes to match against, and only a
  // strong unique match — anything else is not ours to claim.
  if (saved.isNotEmpty && text.split(' ').length <= 5) {
    final candidates = _routeCandidates(text, saved);
    if (candidates.length == 1 &&
        _routeNameScore(text, candidates.single) >= 0.85) {
      return {'action': 'check_route', 'route': candidates.single};
    }
  }
  return null;
}

/// The spoken route name in a check-route ask, '' for a bare
/// "my route", or null when [text] is not a route check.
/// Covers how/check/what-about/risk/cameras/status forms,
/// "route to X", "X route risk", and the recognizer's
/// "root" for "route" (Gabriel, 2026-12-27).
String? _checkRouteIntent(String text) {
  var t = text.trim();
  // A trailing settings clause is parsed separately.
  t = t
      .split(RegExp(r'\s+and\s+(?:turn|use|switch|set|change)\b'))
      .first
      .trim();
  // Lead-in filler.
  t = t.replaceAll(
    RegExp(
      r"^(?:hey )?(?:freda |frida )?(?:please )?"
      r"(?:can you |could you |would you )?(?:please )?",
    ),
    '',
  );
  // Trailing filler.
  t = t.replaceAll(
    RegExp(
      r'\s+(?:please|for me|today|tonight|tomorrow|right now|now|looking)$',
    ),
    '',
  );
  const r = r'(?:route|root|routes|roots)';
  const tail =
      r'(?:\s+(?:risk|status|cameras|looking|safe|clear|bad|okay|ok|'
      r'high risk|today|tonight|tomorrow|right now|now|please))*';
  final patterns = <RegExp>[
    // safer route/root (bare or named) — choice list when ambiguous
    RegExp('^(?:is there |any )?(?:a )?safer $r\$'),
    RegExp(
      '^(?:is there |any |find |suggest |recommend )?(?:a |the )?safer $r '
      '(?:for )?(?:my |the )?(.+? )?$r\$',
    ),
    // how are the cameras on my X route
    RegExp(
      r'^how (?:are|is) (?:the )?cameras on (?:my |the )?(.+? )?'
      '$r$tail\$',
    ),
    // how is / how's / how risky|bad|safe|clear is my X route
    RegExp(
      "^how(?:'s| s| is| are| risky is| bad is| safe is| clear is| busy is)? "
      '(?:my |the )?(.+? )?$r$tail\$',
    ),
    // is/are my X route safe/clear/bad/okay/high risk
    RegExp(
      '^(?:is|are) (?:my |the )?(.+? )?$r'
      r'(?:\s+(?:safe|clear|bad|okay|ok|high risk|risky))?$',
    ),
    // check/show/tell me about/look at/pull up my X route,
    // check the risk on my X route, check cameras on my X route
    RegExp(
      '^(?:check|show me|tell me about|give me|look at|pull up) '
      '(?:the )?(?:risk on |cameras on |status of )?(?:my |the )?(.+? )?$r$tail\$',
    ),
    // what about my X route / what's the risk on my X route
    RegExp(
      "^(?:what about|what(?:'s| s| is) (?:the )?(?:risk|cameras|status) on) "
      '(?:my |the )?(.+? )?$r$tail\$',
    ),
    // risk/cameras/any cameras on my X route,
    // what cameras are on my X route
    RegExp(
      '^(?:what )?(?:risk|ticket risk|cameras|any cameras|'
      'high risk cameras|any high risk cameras) (?:are )?on '
      '(?:my |the )?(.+? )?$r$tail\$',
    ),
    // route to X (risk), check/how is/what about route to X,
    // risk/cameras on the route to X, is the route to X safe
    RegExp(
      '^(?:check |how(?:\'s| s| is)? |what about |is |are )?'
      '(?:the |my )?$r to (.+?)$tail\$',
    ),
    RegExp(
      '^(?:what )?(?:risk|ticket risk|cameras|any cameras|'
      'high risk cameras|any high risk cameras) (?:are )?on '
      '(?:the |my )?$r to (.+?)$tail\$',
    ),
    // X route risk/status, my X route, bare route/root/status
    RegExp('^(?:my |the )?(.+? )?$r$tail\$'),
  ];
  for (final pattern in patterns) {
    final m = pattern.firstMatch(t);
    if (m == null) continue;
    var name = (m.groupCount >= 1 ? m.group(1) ?? '' : '').trim();
    name = name.replaceAll(RegExp(r'^(?:my|the)\s+'), '');
    // Verbs/topics mean this was a save/rename/remove, a route
    // watch, or a conditions ask — not a route check. Without
    // this, "watch my route" and "traffic on my route" would be
    // claimed here as route names ("watch my", "traffic on my").
    if (RegExp(
      r'^(?:save|plan|make|create|rename|remove|delete|watch|'
      r'stop|report|conditions|traffic|weather|school|camera|'
      r'keep|alert|unwatch)\b',
    ).hasMatch(name)) {
      return null;
    }
    return name;
  }
  return null;
}

Map<String, Object?> _routeName(String text) {
  final m = RegExp(r'\b(?:call|name) it (.+)$').firstMatch(text);
  if (m == null) return const {};
  return {'route_name': _titleish(_cleanPlace(m.group(1)!))};
}

/// Exact/fuzzy saved-route resolution for rename/remove:
/// unique strong fuzzy match, else the spoken name passes
/// through — the validator drops it with a plain spoken
/// reason listing the saved routes, never a guess.
String _resolveRouteName(String spoken, List<String> saved) {
  final candidates = _routeCandidates(spoken, saved);
  if (candidates.length == 1) return candidates.single;
  return _titleish(spoken);
}

/// Saved routes [spoken] could mean, best first: exact, then
/// strong fuzzy scores within a small margin of the best.
/// One entry = unique pick; several = ask which; none =
/// unknown name.
List<String> _routeCandidates(String spoken, List<String> saved) {
  final scored = [
    for (final s in saved) (name: s, score: _routeNameScore(spoken, s)),
  ]..sort((a, b) => b.score.compareTo(a.score));
  if (scored.isEmpty || scored.first.score < 0.72) return const [];
  final best = scored.first.score;
  return [
    for (final e in scored)
      if (e.score >= 0.72 && best - e.score <= 0.08) e.name,
  ];
}

List<String> _nameTokens(String s) => s
    .toLowerCase()
    .replaceAll(RegExp(r"[^a-z0-9 ]"), ' ')
    .split(' ')
    .where(
      (w) =>
          w.isNotEmpty &&
          !const {
            'my',
            'the',
            'route',
            'root',
            'routes',
            'roots',
            'to',
          }.contains(w),
    )
    .toList();

/// 0..1 spoken-vs-saved name similarity: exact 1, token
/// subset ("heights" for "Chicago Heights") high, per-token
/// edit/phonetic similarity otherwise ("chicgo hights",
/// "sisero" for Cicero), lightly penalized for extra saved
/// words the driver did not say.
double _routeNameScore(String spoken, String saved) {
  final want = _nameTokens(spoken);
  final have = _nameTokens(saved);
  if (want.isEmpty || have.isEmpty) return 0;
  if (want.join(' ') == have.join(' ')) return 1;
  var total = 0.0;
  for (final w in want) {
    var best = 0.0;
    for (final h in have) {
      final sim = _tokenSimilarity(w, h);
      if (sim > best) best = sim;
    }
    total += best;
  }
  var score = total / want.length;
  if (have.length > want.length) {
    score -= 0.05 * (have.length - want.length);
  }
  if (want.length > have.length) {
    score -= 0.05 * (want.length - have.length);
  }
  // Recognizer word splits/joins: "west pull man" for
  // "West Pullman" (Gabriel's exact ask, 2026-12-27),
  // "chicagoheights" for "Chicago Heights".
  final joinedWant = want.join();
  final joinedHave = have.join();
  final joinedSim = joinedWant == joinedHave
      ? 1.0
      : 1 -
            _editDistance(joinedWant, joinedHave) /
                (joinedWant.length > joinedHave.length
                    ? joinedWant.length
                    : joinedHave.length);
  if (joinedSim > score) score = joinedSim;
  return score < 0 ? 0 : score;
}

double _tokenSimilarity(String a, String b) {
  if (a == b) return 1;
  String fold(String t) =>
      t.replaceAll('ci', 'si').replaceAll('ce', 'se').replaceAll('ph', 'f');
  if (fold(a) == fold(b)) return 0.95;
  if (a.length >= 3 && (b.startsWith(a) || a.startsWith(b))) return 0.9;
  final dist = _editDistance(fold(a), fold(b));
  final maxLen = a.length > b.length ? a.length : b.length;
  final sim = 1 - dist / maxLen;
  return sim >= 0.65 ? sim : 0;
}

int _editDistance(String a, String b) {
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

String _titleish(String s) => s
    .trim()
    .split(' ')
    .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
    .join(' ');

List<Map<String, Object?>> _parseSettings(String text) {
  final out = <Map<String, Object?>>[];
  final seen = <String>{};
  void add(String setting, String value) {
    if (seen.add('$setting=$value')) {
      out.add({'action': 'set_setting', 'setting': setting, 'value': value});
    }
  }

  // Theme
  if (RegExp(r'\bdark (mode|theme)\b').hasMatch(text)) {
    add('theme', 'dark');
  } else if (RegExp(r'\blight (mode|theme)\b').hasMatch(text)) {
    add('theme', 'light');
  } else if (RegExp(r'\b(system|auto) (mode|theme)\b|theme to system\b')
      .hasMatch(text)) {
    add('theme', 'system');
  }
  // Map
  if (RegExp(r'\boffline map\b').hasMatch(text)) {
    add('map_mode', 'offline');
  } else if (RegExp(r'\bgoogle map').hasMatch(text)) {
    add('map_mode', 'google');
  }
  // Brain provider / tier / preset
  if (RegExp(r'\b(api|advanced|cloud) brain\b|brain to api\b').hasMatch(text)) {
    add('brain_provider', 'api');
  } else if (RegExp(
    r'\b(on[- ]device|local|offline) brain\b|brain to on[- ]device\b',
  ).hasMatch(text)) {
    add('brain_provider', 'on_device');
  }
  for (final tier in ['fastest', 'fast', 'balanced', 'smartest']) {
    if (RegExp('\\b$tier (brain|tier|model)\\b').hasMatch(text) ||
        RegExp('brain (tier )?to $tier\\b').hasMatch(text)) {
      add('brain_local_model', tier);
    }
  }
  for (final preset in [
    'gemini',
    'openai',
    'grok',
    'deepseek',
    'openrouter',
    'groq',
    'ollama',
    'lmstudio',
  ]) {
    if (RegExp('\\b(?:use|switch to|brain to) $preset\\b').hasMatch(text)) {
      add('brain_preset', preset);
    }
  }
  // On/off toggles: "turn wake word off", "wake word on",
  // "turn on spoken alerts"
  const toggles = {
    'wake word': 'wake_word',
    'voice commands': 'voice_commands',
    'spoken alerts': 'spoken_alerts',
    'tap sounds': 'tap_sounds',
    'morning digest': 'morning_digest',
    'weekly digest': 'weekly_digest',
    'background alerts': 'background_alerts',
  };
  toggles.forEach((spoken, setting) {
    if (RegExp(
      '\\bturn (?:the )?$spoken (on|off)\\b|'
      '\\bturn (on|off) (?:the )?$spoken\\b|'
      '\\b$spoken (on|off)\\b',
    ).hasMatch(text)) {
      final m = RegExp(
        '\\b(?:turn (?:the )?$spoken|turn|'
        '$spoken) (on|off)\\b|\\bturn (on|off) (?:the )?$spoken\\b',
      ).firstMatch(text);
      final value = m?.group(1) ?? m?.group(2);
      if (value != null) add(setting, value);
    }
  });
  // Units
  if (RegExp(r'\b(metric|kilometers|km)\b').hasMatch(text) &&
      RegExp(r'\b(units|use|switch|turn)\b').hasMatch(text)) {
    add('units', 'metric');
  } else if (RegExp(r'\b(imperial|miles|mph)\b').hasMatch(text) &&
      RegExp(r'\b(units|use|switch|turn)\b').hasMatch(text)) {
    add('units', 'imperial');
  }
  // Alert distance / risk threshold
  final dist = RegExp(r'alert distance (?:to )?(100|250|500|1000)\b')
      .firstMatch(text);
  if (dist != null) add('alert_distance_m', dist.group(1)!);
  final risk = RegExp(
    r'risk (?:alert )?threshold (?:to )?(50|60|70|75|80|90)\b',
  ).firstMatch(text);
  if (risk != null) add('risk_threshold_pct', risk.group(1)!);
  // GPU off is the only GPU setting voice may set.
  if (RegExp(r'\b(turn off|disable) (the )?gpu\b|\bgpu off\b').hasMatch(text)) {
    add('brain_gpu', 'off');
  }
  return out;
}

/// True when [text] is only the matched route/settings clauses
/// plus filler. Conservative: any leftover content word means
/// the brain should plan the whole request.
bool _fullyCovered(String text, bool hasRoute) {
  var rest = ' $text ';
  // Remove setting phrases.
  const phrases = [
    'dark mode',
    'light mode',
    'system mode',
    'auto mode',
    'dark theme',
    'light theme',
    'system theme',
    'offline map',
    'google map',
    'google maps',
    'api brain',
    'advanced brain',
    'cloud brain',
    'on-device brain',
    'on device brain',
    'local brain',
    'offline brain',
    'fastest brain',
    'fast brain',
    'balanced brain',
    'smartest brain',
    'fastest tier',
    'fast tier',
    'balanced tier',
    'smartest tier',
    'wake word',
    'voice commands',
    'spoken alerts',
    'tap sounds',
    'morning digest',
    'weekly digest',
    'background alerts',
    'alert distance',
    'risk threshold',
    'risk alert threshold',
    'gpu',
  ];
  // Longest first: "google maps" before "google map", or the
  // trailing s survives and the request looks uncovered.
  final ordered = [...phrases]..sort((a, b) => b.length - a.length);
  for (final p in ordered) {
    rest = rest.replaceAll(p, ' ');
  }
  rest = rest.replaceAll(
    RegExp(
      r'\b(turn|switch|use|set|change|to|on|off|the|a|an|my|'
      r'please|and|then|also|brain|tier|model|theme|map|mode|'
      r'units|metric|imperial|kilometers|miles|mph|km|'
      r'gemini|openai|grok|deepseek|openrouter|groq|ollama|'
      r'lmstudio|fastest|fast|balanced|smartest|100|250|500|'
      r'1000|50|60|70|75|80|90|meters|percent)\b',
    ),
    ' ',
  );
  if (hasRoute) {
    // The route clause consumed the whole sentence shape
    // (anchored patterns); leftover place words are expected.
    // Only reject when a second, unrelated verb clause remains.
    return !RegExp(
      r'\b(alert me|watch|save (?!a (?:route|root)|the (?:route|root)|my (?:route|root)|route|root)|'
      r'read|why|nearest|digest at|remind)\b',
    ).hasMatch(text.replaceAll(RegExp(r'save (?:a |the |my )?route'), ''));
  }
  return rest.trim().isEmpty;
}
