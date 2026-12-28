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

  final actions = <Map<String, Object?>>[];

  final route = _parseRoute(text, savedRouteNames);
  if (route != null) actions.add(route);

  actions.addAll(_parseSettings(text));

  if (actions.isEmpty) return null;

  // Only claim the request when what remains after removing
  // the matched clauses is connectors/filler. Otherwise the
  // driver asked for something else too — let the brain plan
  // the whole thing rather than silently dropping part of it.
  if (!_fullyCovered(text, route != null)) return null;
  return actions;
}

String _normalize(String s) => s
    .toLowerCase()
    .replaceAll('’', "'")
    .replaceAll(RegExp(r'[.!?]+$'), '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

String _cleanPlace(String raw) {
  var p = raw.trim();
  // Cut trailing clauses that are not part of the place.
  p = p.split(
    RegExp(
      r'\s+(and|then)\s+(turn|use|switch|set|save|check)\b|'
      r'\s+(please|for me|tomorrow|today|tonight)\s*$|'
      r'\s+and\s+(call|name) it\b',
    ),
  ).first.trim();
  p = p.replaceAll(RegExp(r'^(the|my)\s+'), '');
  return p;
}

Map<String, Object?>? _parseRoute(String text, List<String> saved) {
  // Rename: "rename my X route to Y"
  var m = RegExp(
    r'^(?:please )?rename (?:my |the )?(.+?) route to (.+)$',
  ).firstMatch(text);
  if (m != null) {
    return {
      'action': 'rename_route',
      'route': _resolveRouteName(m.group(1)!, saved),
      'new_name': _titleish(m.group(2)!),
    };
  }
  // Remove: "remove/delete my X route" (confirmation gates it)
  m = RegExp(
    r'^(?:please )?(?:remove|delete) (?:my |the )?(.+?) route$',
  ).firstMatch(text);
  if (m != null) {
    return {
      'action': 'remove_route',
      'route': _resolveRouteName(m.group(1)!, saved),
    };
  }
  // Check: "how is my X route", "check my X route",
  // "how risky is the X route", "how is my route"
  m = RegExp(
    r"^(?:how(?:'s| is| risky is| bad is)?|check|what about) "
    r'(?:my |the )?(.+? )?route(?: risk)?(?: today| tomorrow| right now)?$',
  ).firstMatch(text);
  if (m != null) {
    final name = (m.group(1) ?? '').trim();
    if (name.isEmpty) {
      if (saved.length == 1) {
        return {'action': 'check_route', 'route': saved.single};
      }
      return null; // ambiguous: brain/readback asks plainly
    }
    return {
      'action': 'check_route',
      'route': _resolveRouteName(name, saved),
    };
  }
  // Save with origin: "save a route from A to B"
  m = RegExp(
    r'^(?:please )?(?:save|plan|make|create) (?:a |the |my )?route '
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
    r'^(?:please )?(?:save|plan|make|create) (?:a |the |my )?route '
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
    r"^(?:i'?m |i am )?going to (.+?)[, ]+(?:please )?"
    r'(?:save|plan) (?:the |that |my )?route$',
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
  return null;
}

Map<String, Object?> _routeName(String text) {
  final m = RegExp(r'\b(?:call|name) it (.+)$').firstMatch(text);
  if (m == null) return const {};
  return {'route_name': _titleish(_cleanPlace(m.group(1)!))};
}

/// Exact/fuzzy saved-route resolution: exact normalized match,
/// else a saved name containing the spoken words (or vice
/// versa). Unresolved names pass through — the validator
/// drops them with a plain spoken reason, never a guess.
String _resolveRouteName(String spoken, List<String> saved) {
  final want = spoken.trim().toLowerCase();
  for (final s in saved) {
    if (s.toLowerCase() == want) return s;
  }
  final contains = saved
      .where(
        (s) =>
            s.toLowerCase().contains(want) ||
            want.contains(s.toLowerCase()),
      )
      .toList();
  if (contains.length == 1) return contains.single;
  return _titleish(spoken);
}

String _titleish(String s) => s
    .trim()
    .split(' ')
    .map(
      (w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}',
    )
    .join(' ');

List<Map<String, Object?>> _parseSettings(String text) {
  final out = <Map<String, Object?>>[];
  final seen = <String>{};
  void add(String setting, String value) {
    if (seen.add('$setting=$value')) {
      out.add({
        'action': 'set_setting',
        'setting': setting,
        'value': value,
      });
    }
  }

  // Theme
  if (RegExp(r'\bdark (mode|theme)\b').hasMatch(text)) {
    add('theme', 'dark');
  } else if (RegExp(r'\blight (mode|theme)\b').hasMatch(text)) {
    add('theme', 'light');
  } else if (RegExp(
    r'\b(system|auto) (mode|theme)\b|theme to system\b',
  ).hasMatch(text)) {
    add('theme', 'system');
  }
  // Map
  if (RegExp(r'\boffline map\b').hasMatch(text)) {
    add('map_mode', 'offline');
  } else if (RegExp(r'\bgoogle map').hasMatch(text)) {
    add('map_mode', 'google');
  }
  // Brain provider / tier / preset
  if (RegExp(
    r'\b(api|advanced|cloud) brain\b|brain to api\b',
  ).hasMatch(text)) {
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
    if (RegExp(
      '\\b(?:use|switch to|brain to) $preset\\b',
    ).hasMatch(text)) {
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
  final dist = RegExp(
    r'alert distance (?:to )?(100|250|500|1000)\b',
  ).firstMatch(text);
  if (dist != null) add('alert_distance_m', dist.group(1)!);
  final risk = RegExp(
    r'risk (?:alert )?threshold (?:to )?(50|60|70|75|80|90)\b',
  ).firstMatch(text);
  if (risk != null) add('risk_threshold_pct', risk.group(1)!);
  // GPU off is the only GPU setting voice may set.
  if (RegExp(r'\b(turn off|disable) (the )?gpu\b|\bgpu off\b')
      .hasMatch(text)) {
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
    'dark mode', 'light mode', 'system mode', 'auto mode',
    'dark theme', 'light theme', 'system theme',
    'offline map', 'google map', 'google maps',
    'api brain', 'advanced brain', 'cloud brain',
    'on-device brain', 'on device brain', 'local brain',
    'offline brain', 'fastest brain', 'fast brain',
    'balanced brain', 'smartest brain', 'fastest tier',
    'fast tier', 'balanced tier', 'smartest tier',
    'wake word', 'voice commands', 'spoken alerts',
    'tap sounds', 'morning digest', 'weekly digest',
    'background alerts', 'alert distance', 'risk threshold',
    'risk alert threshold', 'gpu',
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
      r'\b(alert me|watch|save (?!a route|the route|my route|route)|'
      r'read|why|nearest|digest at|remind)\b',
    ).hasMatch(
      text.replaceAll(RegExp(r'save (?:a |the |my )?route'), ''),
    );
  }
  return rest.trim().isEmpty;
}
