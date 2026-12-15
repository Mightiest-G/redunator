// Redunator AI brain, Phase 1 (2026-12-15): the fixed action
// vocabulary and its deterministic validator.
//
// Gabriel approved the brain in three phases. Phase 1 is the
// safety core every later phase builds on, following the
// Cocoonance planner rule: THE BRAIN PROPOSES, THE VALIDATOR
// DISPOSES. The brain (an LLM the user configures with their own
// key, see brain_client.dart) never acts directly and its own
// wording is never spoken. It may only propose actions from the
// vocabulary below, as JSON. Every proposed action is validated
// deterministically here before anything executes:
//
// - the action name must be in the vocabulary (there are NO
//   spend / send / share-location / delete-account verbs, and
//   there never will be in this vocabulary);
// - fields must be exactly the fields that action allows —
//   invented fields are rejected, never ignored;
// - camera names must resolve to a REAL camera in the actual
//   camera list (exact normalized match, or a confident fuzzy
//   match with a clear margin — the same thresholds the voice
//   parser uses); an invented or ambiguous camera is dropped;
// - times must be in range, enums must be enum values;
// - a plan is capped at [kBrainMaxPlanSteps] steps.
//
// Invalid actions are dropped and reported in the spoken
// readback (brain_service.dart asks the brain once to repair,
// then reports whatever is still invalid). Nothing invalid is
// ever silently guessed or executed.
//
// Consequential actions (change settings, set alerts, save or
// remove cameras, watch areas) require spoken confirmation
// before execution. Read-only actions answer immediately with
// deterministic text built from real app data (brain_executor
// .dart) — never from the brain's own words.
//
// Pure Dart, no plugins: fully unit-tested headless
// (test/brain_test.dart).
import 'dart:convert';

import 'voice_command_parser.dart';

/// Hard cap on plan length. Driving discipline: a spoken plan
/// must stay short enough to hold in your head and refuse.
const int kBrainMaxPlanSteps = 8;

/// The only actions the brain may propose. Nothing else executes,
/// however the brain phrases it.
enum BrainActionKind {
  setDigestTime,
  saveCamera,
  removeSavedCamera,
  setAlert,
  watchArea,
  stopWatch,
  reportTicket,
  explainRisk,
  safestDeparture,
  readDigest,
  nearestCamera,
  riskAt,
}

/// Field shapes the validator knows how to check.
enum BrainFieldType {
  /// A camera name that must resolve to a real camera.
  camera,

  /// A watch-area name that must match an existing watch area.
  area,

  /// Integer hour, 0-23.
  hour,

  /// Integer minute, 0-59.
  minute,

  /// Watch radius in metres; one of [kBrainRadiusOptionsM].
  radius,

  /// 'today' or 'tomorrow' (one-off alert day).
  day,
}

class BrainFieldSpec {
  const BrainFieldSpec(this.type, {this.required = false, this.hint = ''});

  final BrainFieldType type;
  final bool required;

  /// One-line description for the brain prompt.
  final String hint;
}

/// Watch radii the brain may pick (same options as the map UI,
/// area_watch_service.dart kWatchAreaRadiusOptions).
const List<int> kBrainRadiusOptionsM = [500, 1000, 2000];

class BrainActionSpec {
  const BrainActionSpec({
    required this.kind,
    required this.wire,
    required this.consequential,
    required this.fields,
    required this.summary,
  });

  final BrainActionKind kind;

  /// The JSON action name the brain must use, e.g. 'save_camera'.
  final String wire;

  /// True when execution changes something (settings, alerts,
  /// saved cameras, watch areas, opening the ticket screen) and
  /// therefore needs spoken confirmation. Read-only actions are
  /// false and answer immediately.
  final bool consequential;

  final Map<String, BrainFieldSpec> fields;

  /// One-line description for the brain prompt and BRAIN.md.
  final String summary;
}

/// THE vocabulary. Single source of truth: the validator, the
/// brain prompt, and the docs table all derive from this list.
/// Adding an action in a later phase means adding a spec here,
/// an executor case, and tests — never a free-form verb.
const List<BrainActionSpec> kBrainActionSpecs = [
  BrainActionSpec(
    kind: BrainActionKind.setDigestTime,
    wire: 'set_digest_time',
    consequential: true,
    fields: {
      'hour': BrainFieldSpec(BrainFieldType.hour, required: true),
      'minute': BrainFieldSpec(BrainFieldType.minute),
    },
    summary: 'Change the morning (and Sunday weekly) digest time.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.saveCamera,
    wire: 'save_camera',
    consequential: true,
    fields: {'camera': BrainFieldSpec(BrainFieldType.camera, required: true)},
    summary: 'Save a camera to the saved list.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.removeSavedCamera,
    wire: 'remove_saved_camera',
    consequential: true,
    fields: {'camera': BrainFieldSpec(BrainFieldType.camera, required: true)},
    summary: 'Remove a camera from the saved list.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.setAlert,
    wire: 'set_alert',
    consequential: true,
    fields: {
      'camera': BrainFieldSpec(BrainFieldType.camera, required: true),
      'hour': BrainFieldSpec(BrainFieldType.hour, required: true),
      'minute': BrainFieldSpec(BrainFieldType.minute),
      'day': BrainFieldSpec(
        BrainFieldType.day,
        hint: '"today" or "tomorrow"; omit for the next occurrence',
      ),
    },
    summary: 'One-off reminder alert for a camera at a time.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.watchArea,
    wire: 'watch_area',
    consequential: true,
    fields: {
      'camera': BrainFieldSpec(
        BrainFieldType.camera,
        required: true,
        hint: 'the watch area is centred on this camera',
      ),
      'radius_m': BrainFieldSpec(
        BrainFieldType.radius,
        hint: 'one of 500, 1000, 2000; default 1000',
      ),
    },
    summary: 'Watch the area around a camera for HIGH-risk days.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.stopWatch,
    wire: 'stop_watch',
    consequential: true,
    fields: {
      'area': BrainFieldSpec(
        BrainFieldType.area,
        required: true,
        hint: 'name of an existing watch area',
      ),
    },
    summary: 'Stop watching an existing watch area.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.reportTicket,
    wire: 'report_ticket',
    consequential: true,
    fields: {},
    summary: 'Open the "I got a ticket" report screen.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.explainRisk,
    wire: 'explain_risk',
    consequential: false,
    fields: {
      'camera': BrainFieldSpec(BrainFieldType.camera, required: true),
      'hour': BrainFieldSpec(BrainFieldType.hour),
    },
    summary: 'Explain why a camera is risky, from its real factors.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.safestDeparture,
    wire: 'safest_departure',
    consequential: false,
    fields: {
      'camera': BrainFieldSpec(
        BrainFieldType.camera,
        hint: 'omit to use the saved cameras',
      ),
    },
    summary: 'Safest hour to leave (hourly estimates).',
  ),
  BrainActionSpec(
    kind: BrainActionKind.readDigest,
    wire: 'read_digest',
    consequential: false,
    fields: {},
    summary: 'Read the saved-camera digest aloud.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.nearestCamera,
    wire: 'nearest_camera',
    consequential: false,
    fields: {},
    summary: 'Nearest camera to the driver right now.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.riskAt,
    wire: 'risk_at',
    consequential: false,
    fields: {
      'camera': BrainFieldSpec(BrainFieldType.camera, required: true),
      'hour': BrainFieldSpec(BrainFieldType.hour),
    },
    summary: 'Risk at a camera, today or at a given hour (estimate).',
  ),
];

BrainActionSpec brainSpecFor(BrainActionKind kind) =>
    kBrainActionSpecs.firstWhere((s) => s.kind == kind);

BrainActionSpec? brainSpecForWire(String wire) {
  for (final s in kBrainActionSpecs) {
    if (s.wire == wire) return s;
  }
  return null;
}

/// One validated action. Camera references are already resolved
/// to a real camera id + canonical intersection name; the brain's
/// raw spelling never reaches the executor.
class BrainAction {
  const BrainAction({
    required this.kind,
    this.cameraId,
    this.cameraName,
    this.areaName,
    this.hour,
    this.minute,
    this.radiusM,
    this.day,
  });

  final BrainActionKind kind;
  final String? cameraId;

  /// Canonical intersection name from the real camera list.
  final String? cameraName;

  /// Existing watch-area name (stop_watch), canonical spelling.
  final String? areaName;
  final int? hour;
  final int? minute;
  final int? radiusM;

  /// 'today' | 'tomorrow' | null (next occurrence).
  final String? day;

  BrainActionSpec get spec => brainSpecFor(kind);
  bool get consequential => spec.consequential;

  Map<String, dynamic> toJson() => {
    'action': spec.wire,
    if (cameraId != null) 'camera_id': cameraId,
    if (cameraName != null) 'camera': cameraName,
    if (areaName != null) 'area': areaName,
    if (hour != null) 'hour': hour,
    if (minute != null) 'minute': minute,
    if (radiusM != null) 'radius_m': radiusM,
    if (day != null) 'day': day,
  };

  /// Deterministic spoken description for the plan readback and
  /// the action log. Built from validated fields only.
  String describe() {
    final cam = cameraName ?? 'that camera';
    return switch (kind) {
      BrainActionKind.setDigestTime =>
        'set your digest time to ${spokenTime(hour ?? 7, minute ?? 0)}',
      BrainActionKind.saveCamera => 'save $cam',
      BrainActionKind.removeSavedCamera =>
        'remove $cam from your saved cameras',
      BrainActionKind.setAlert =>
        'alert you about $cam at ${spokenTime(hour ?? 0, minute ?? 0)}'
            '${day == null ? '' : ' $day'}',
      BrainActionKind.watchArea =>
        'watch the area around $cam, '
            '${_radiusLabel(radiusM ?? 1000)} radius',
      BrainActionKind.stopWatch => 'stop watching ${areaName ?? 'that area'}',
      BrainActionKind.reportTicket => 'open the ticket report screen',
      BrainActionKind.explainRisk => 'explain the risk at $cam',
      BrainActionKind.safestDeparture =>
        cameraName == null
            ? 'work out the safest time to leave'
            : 'work out the safest time to pass $cam',
      BrainActionKind.readDigest => 'read your digest',
      BrainActionKind.nearestCamera => 'find your nearest camera',
      BrainActionKind.riskAt =>
        hour == null
            ? 'check the risk at $cam'
            : 'check the risk at $cam at ${spokenTime(hour!, 0)}',
    };
  }

  static String _radiusLabel(int radiusM) => radiusM >= 1000
      ? '${(radiusM / 1000).toStringAsFixed(radiusM % 1000 == 0 ? 0 : 1)} kilometres'
      : '$radiusM metres';
}

/// "6:30 in the morning", "7 in the evening", "midnight", "noon".
String spokenTime(int hour, int minute) {
  final h = hour % 24;
  final base = switch (h) {
    0 => 'midnight',
    12 => 'noon',
    < 12 => '$h in the morning',
    _ => '${h - 12} in the evening',
  };
  if (minute == 0) return base;
  if (h == 0 || h == 12) {
    // "12:30 at night" / "12:30 in the afternoon" read better
    // than "midnight 30".
    return '12:${minute.toString().padLeft(2, '0')} '
        '${h == 0 ? 'at night' : 'in the afternoon'}';
  }
  final hour12 = h < 12 ? h : h - 12;
  return '$hour12:${minute.toString().padLeft(2, '0')} '
      '${h < 12 ? 'in the morning' : 'in the evening'}';
}

/// One proposed action the validator dropped, with the plain
/// reason. Reported in the readback and sent back to the brain
/// in the one repair re-ask.
class DroppedBrainAction {
  const DroppedBrainAction({required this.label, required this.reason});

  /// Short human label, e.g. 'save_camera' or 'step 9'.
  final String label;
  final String reason;

  String get spoken => '$label: $reason';
}

/// Real-world state the validator checks proposals against.
/// Built fresh from the app services for every request — the
/// brain's claims about what exists are never trusted.
class BrainValidationContext {
  const BrainValidationContext({
    required this.cameras,
    required this.savedCameraIds,
    required this.watchAreaNames,
  });

  /// The actual camera list (red-light + speed).
  final List<({String cameraId, String intersection})> cameras;

  /// Camera ids currently saved (remove_saved_camera must name
  /// one of these).
  final Set<String> savedCameraIds;

  /// Existing watch-area names (stop_watch must name one).
  final List<String> watchAreaNames;
}

class BrainValidation {
  const BrainValidation({required this.actions, required this.dropped});

  final List<BrainAction> actions;
  final List<DroppedBrainAction> dropped;

  bool get needsConfirmation => actions.any((a) => a.consequential);
}

/// Extracts the action list from raw brain text. Accepts a JSON
/// object {"actions": [...]} or a bare JSON array, optionally
/// wrapped in prose or a code fence. Throws [FormatException]
/// with a plain reason when there is no usable JSON — the caller
/// treats that as an invalid plan (one repair re-ask, then a
/// plain spoken failure). Extraction is tolerant; validation of
/// what was extracted is strict.
List<dynamic> parseBrainPlan(String rawText) {
  final text = rawText.trim();
  if (text.isEmpty) {
    throw const FormatException('the brain returned an empty answer');
  }
  Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    // Tolerate prose/fences around the JSON: take the widest
    // {...} or [...] span and try that. Anything inside is still
    // fully validated below.
    final startObj = text.indexOf('{');
    final startArr = text.indexOf('[');
    final starts = [startObj, startArr].where((i) => i >= 0).toList()..sort();
    var ok = false;
    for (final start in starts) {
      final end = text.lastIndexOf(text[start] == '{' ? '}' : ']');
      if (end <= start) continue;
      try {
        decoded = jsonDecode(text.substring(start, end + 1));
        ok = true;
        break;
      } on FormatException {
        continue;
      }
    }
    if (!ok) {
      throw const FormatException(
        'the brain did not answer with a usable action list',
      );
    }
  }
  if (decoded is List) return decoded;
  if (decoded is Map) {
    final actions = decoded['actions'];
    if (actions is List) return actions;
    // A single action object is a one-step plan.
    if (decoded['action'] is String) return [decoded];
    throw const FormatException('the brain answer had no "actions" list');
  }
  throw const FormatException(
    'the brain did not answer with a usable action list',
  );
}

/// Validates every proposed action. Returns the actions that may
/// execute and the dropped ones with reasons. This function is
/// the gate: nothing reaches the executor except through here
/// (or through the deterministic voice parser, which has its own
/// fixed shapes).
BrainValidation validateBrainPlan(
  List<dynamic> rawActions,
  BrainValidationContext context,
) {
  final actions = <BrainAction>[];
  final dropped = <DroppedBrainAction>[];
  for (var i = 0; i < rawActions.length; i++) {
    final raw = rawActions[i];
    if (i >= kBrainMaxPlanSteps) {
      dropped.add(
        DroppedBrainAction(
          label: 'step ${i + 1}',
          reason: 'over the $kBrainMaxPlanSteps-step limit for a spoken plan',
        ),
      );
      continue;
    }
    final (action, drop) = _validateOne(raw, context);
    if (action != null) {
      actions.add(action);
    } else {
      dropped.add(drop!);
    }
  }
  return BrainValidation(actions: actions, dropped: dropped);
}

(BrainAction?, DroppedBrainAction?) _validateOne(
  dynamic raw,
  BrainValidationContext context,
) {
  DroppedBrainAction drop(String label, String reason) =>
      DroppedBrainAction(label: label, reason: reason);

  if (raw is! Map) {
    return (null, drop('a step', 'it was not an action object'));
  }
  final map = raw.map((k, v) => MapEntry(k.toString(), v));
  final wireRaw = map['action'];
  if (wireRaw is! String || wireRaw.trim().isEmpty) {
    return (null, drop('a step', 'it named no action'));
  }
  final wire = wireRaw.trim();
  final spec = brainSpecForWire(wire);
  if (spec == null) {
    // Includes every spend/send/share/delete verb a brain might
    // invent: not in the vocabulary, never executes.
    return (
      null,
      drop(
        _sanitizeLabel(wire),
        'that action is not in the vocabulary Redunator allows',
      ),
    );
  }
  final label = spec.wire;

  // No invented fields: every key must be 'action' or a field
  // this action declares.
  for (final key in map.keys) {
    if (key == 'action') continue;
    if (!spec.fields.containsKey(key)) {
      return (
        null,
        drop(label, 'it had an invented field "${_sanitizeLabel(key)}"'),
      );
    }
  }

  String? cameraId;
  String? cameraName;
  String? areaName;
  int? hour;
  int? minute;
  int? radiusM;
  String? day;

  for (final entry in spec.fields.entries) {
    final field = entry.key;
    final fieldSpec = entry.value;
    final value = map[field];
    if (value == null) {
      if (fieldSpec.required) {
        return (null, drop(label, 'it was missing "$field"'));
      }
      continue;
    }
    switch (fieldSpec.type) {
      case BrainFieldType.camera:
        if (value is! String || value.trim().isEmpty) {
          return (null, drop(label, '"camera" must be a camera name'));
        }
        final resolved = _resolveCamera(value, context);
        if (resolved == null) {
          final near = matchCameras(value, context.cameras, limit: 1);
          final hint = near.isEmpty
              ? ''
              : ' (closest real camera: ${near.first.intersection})';
          return (
            null,
            drop(
              label,
              'no real camera matches "${_sanitizeLabel(value)}"$hint',
            ),
          );
        }
        cameraId = resolved.cameraId;
        cameraName = resolved.intersection;
      case BrainFieldType.area:
        if (value is! String || value.trim().isEmpty) {
          return (null, drop(label, '"area" must be a watch-area name'));
        }
        final resolved = _resolveArea(value, context.watchAreaNames);
        if (resolved == null) {
          return (
            null,
            drop(
              label,
              'there is no watch area called "${_sanitizeLabel(value)}"',
            ),
          );
        }
        areaName = resolved;
      case BrainFieldType.hour:
        final h = _asInt(value);
        if (h == null || h < 0 || h > 23) {
          return (
            null,
            drop(label, 'hour must be a whole number from 0 to 23'),
          );
        }
        hour = h;
      case BrainFieldType.minute:
        final m = _asInt(value);
        if (m == null || m < 0 || m > 59) {
          return (
            null,
            drop(label, 'minute must be a whole number from 0 to 59'),
          );
        }
        minute = m;
      case BrainFieldType.radius:
        final r = _asInt(value);
        if (r == null || !kBrainRadiusOptionsM.contains(r)) {
          return (
            null,
            drop(
              label,
              'radius_m must be one of ${kBrainRadiusOptionsM.join(', ')}',
            ),
          );
        }
        radiusM = r;
      case BrainFieldType.day:
        if (value is! String ||
            !const {'today', 'tomorrow'}.contains(value.trim().toLowerCase())) {
          return (null, drop(label, 'day must be "today" or "tomorrow"'));
        }
        day = value.trim().toLowerCase();
    }
  }

  // State-dependent checks the field types cannot express.
  if (spec.kind == BrainActionKind.removeSavedCamera &&
      cameraId != null &&
      !context.savedCameraIds.contains(cameraId)) {
    return (null, drop(label, '$cameraName is not in your saved cameras'));
  }

  return (
    BrainAction(
      kind: spec.kind,
      cameraId: cameraId,
      cameraName: cameraName,
      areaName: areaName,
      hour: hour,
      minute: minute,
      radiusM: radiusM,
      day: day,
    ),
    null,
  );
}

/// Integral JSON numbers only: 7 and 7.0 pass, 7.5 and "7" do not.
int? _asInt(dynamic value) {
  if (value is int) return value;
  if (value is double && value == value.roundToDouble()) {
    return value.toInt();
  }
  return null;
}

/// Resolves a brain-supplied camera name to a real camera: exact
/// normalized match first, then the voice parser's fuzzy match
/// but only when it is confident with a clear margin. Anything
/// less is invalid — the brain gets a repair re-ask naming the
/// closest real camera, and the driver hears the drop.
({String cameraId, String intersection})? _resolveCamera(
  String name,
  BrainValidationContext context,
) {
  final wanted = normalizeCameraName(name);
  if (wanted.isEmpty) return null;
  for (final cam in context.cameras) {
    if (normalizeCameraName(cam.intersection) == wanted) return cam;
  }
  // The brain may also name a camera by its id (it sees ids in
  // the candidate list). An id that exists is unambiguous.
  for (final cam in context.cameras) {
    if (cam.cameraId == name.trim()) return cam;
  }
  final matches = matchCameras(name, context.cameras);
  if (matches.isEmpty) return null;
  final top = matches.first;
  final margin = matches.length > 1 ? top.score - matches[1].score : 1.0;
  if (top.score >= kCameraMatchConfident && margin >= kCameraMatchMargin) {
    return (cameraId: top.cameraId, intersection: top.intersection);
  }
  return null;
}

/// Watch-area names: exact normalized match, or a unique
/// substring match ("state" for "STATE AND 79TH"). Ambiguous or
/// unknown names are invalid.
String? _resolveArea(String name, List<String> areaNames) {
  final wanted = normalizeCameraName(name);
  if (wanted.isEmpty) return null;
  for (final area in areaNames) {
    if (normalizeCameraName(area) == wanted) return area;
  }
  final contains = areaNames
      .where((a) => normalizeCameraName(a).contains(wanted))
      .toList();
  return contains.length == 1 ? contains.first : null;
}

/// Brain-supplied strings that get spoken back (in dropped-step
/// reasons) are length-capped and stripped to plain characters.
String _sanitizeLabel(String raw) {
  final cleaned = raw
      .replaceAll(RegExp(r"[^A-Za-z0-9 &'_-]"), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (cleaned.isEmpty) return 'a step';
  return cleaned.length <= 48 ? cleaned : '${cleaned.substring(0, 48)}…';
}

/// The vocabulary as prompt text for the brain. Generated from
/// [kBrainActionSpecs] so the prompt can never drift from the
/// validator.
String brainVocabularyPrompt() {
  final lines = <String>[];
  for (final spec in kBrainActionSpecs) {
    final fields = spec.fields.entries
        .map((e) {
          final req = e.value.required ? 'required' : 'optional';
          final hint = e.value.hint.isEmpty ? '' : ', ${e.value.hint}';
          return '"${e.key}" (${_fieldTypeLabel(e.value.type)}, $req$hint)';
        })
        .join(', ');
    lines.add(
      '- {"action": "${spec.wire}"${fields.isEmpty ? '' : ', $fields'}}'
      ' — ${spec.summary}'
      '${spec.consequential ? ' (needs driver confirmation)' : ' (read-only)'}',
    );
  }
  return lines.join('\n');
}

String _fieldTypeLabel(BrainFieldType type) => switch (type) {
  BrainFieldType.camera => 'real camera name',
  BrainFieldType.area => 'existing watch-area name',
  BrainFieldType.hour => 'integer 0-23',
  BrainFieldType.minute => 'integer 0-59',
  BrainFieldType.radius => 'integer metres',
  BrainFieldType.day => 'string',
};
