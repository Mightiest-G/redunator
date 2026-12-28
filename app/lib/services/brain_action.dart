// Redunator AI brain, Phase 1 (2026-12-15) + Phase 2 planning
// actions: the fixed action vocabulary and its deterministic
// validator.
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

/// Hard cap on intermediate stops in one departure plan
/// (Phase 2). More stops than this is a different trip, and a
/// spoken plan must stay holdable in your head.
const int kBrainMaxPlanStops = 4;

/// Driver-stated drive time bounds, minutes (Phase 2). Outside
/// this the brain misheard; the step drops for repair.
const int kBrainMinDriveMinutes = 5;
const int kBrainMaxDriveMinutes = 240;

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

  /// Phase 2: plan a drive to a saved place / camera area by a
  /// time (or the calmest departure in the next few hours).
  /// The plan is computed deterministically on the phone
  /// (brain_planner.dart), spoken in one breath, and only sets
  /// a departure alert after spoken confirmation.
  planDeparture,

  /// Phase 2: same validated fields, asked for directly as an
  /// alert ("set a departure alert for..."). The departure
  /// time is still computed deterministically, never proposed
  /// by the brain.
  setDepartureAlert,

  /// Route saving: plan a route to a named place (city,
  /// address, saved place, or camera), speak the camera
  /// intersections it crosses, and only save it after spoken
  /// confirmation. Geocoding/routing happen on the phone at
  /// preview time; the brain only copies the driver's words.
  saveRoute,

  /// Read-only: risk check for a saved route, from its saved
  /// intersections (works offline from the stored snapshot).
  checkRoute,

  /// Rename a saved route (confirmation + undo).
  renameRoute,

  /// Remove a saved route (confirmation + undo restores it).
  removeRoute,

  /// Configure one whitelisted safe setting on the driver's
  /// behalf (theme, units, map mode, alert toggles, brain
  /// provider/preset/model/tier...). Confirmation + undo.
  /// Forbidden by construction: API keys, base URLs, GPU
  /// enable, downloads/deletes, purchases, permissions.
  setSetting,

  /// Read-only: live conditions (weather / traffic / school
  /// zone / camera status) from /live/conditions, optionally
  /// scoped to a saved route's cameras or one camera. Degrades
  /// honestly when the backend has no conditions yet.
  checkConditions,

  /// Read-only: reported status of one camera (or a route's
  /// cameras) — active / flashing / out / removed / new.
  cameraStatus,

  /// Report a camera flashing / out of service / removed, or a
  /// new camera at a named intersection. Confirmation first;
  /// privacy-safe (public camera/intersection only, never GPS).
  /// Cannot be undone once sent — the executor says so.
  reportCamera,

  /// Watch a saved route: recheck before the driver's departure
  /// (time + days) and alert on a risk spike / HIGH increase /
  /// conditions change, with a safer-route offer. Confirmation
  /// + undo (restores the prior watch, or none).
  watchRoute,

  /// Stop watching a saved route. Confirmation + undo.
  stopRouteWatch,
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

  /// Phase 2 destination: a real camera OR an existing saved
  /// watch area (a saved place). Anything else — "home" with no
  /// such saved area, an invented intersection — drops with
  /// the closest real camera named.
  destination,

  /// Phase 2 stops: a list of real camera names, capped at
  /// [kBrainMaxPlanStops]. Every stop must resolve; one bad
  /// stop drops the step for repair, never silently skipped.
  cameraList,

  /// Phase 2 driver-stated drive time in minutes,
  /// [kBrainMinDriveMinutes]–[kBrainMaxDriveMinutes]. Only
  /// when the driver actually stated one.
  driveMinutes,

  /// Route saving: free-text place the driver named (city,
  /// address, saved place, camera). Length-capped and
  /// character-checked; resolved on the phone, never trusted
  /// as coordinates.
  place,

  /// Existing saved-route name; must match a real saved route.
  route,

  /// New saved-route name; plain text, length-capped, must not
  /// collide with another saved route.
  newRouteName,

  /// Whitelisted setting name (kBrainSettingSpecs).
  setting,

  /// Value for that setting, checked against its whitelist.
  settingValue,

  /// Conditions topic: conditions / weather / traffic /
  /// school_zone / camera_status.
  conditionsFocus,

  /// Camera report kind: flashing / out / removed / new.
  reportType,

  /// Route-watch departure days: list of weekday numbers
  /// (1 = Monday .. 7 = Sunday) or day names.
  weekdays,

  /// Route-watch recheck lead time, one of 15/30/45/60 minutes.
  leadMinutes,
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
  BrainActionSpec(
    kind: BrainActionKind.planDeparture,
    wire: 'plan_departure',
    consequential: true,
    fields: {
      'destination': BrainFieldSpec(
        BrainFieldType.destination,
        required: true,
        hint:
            'a real camera name from the candidates/saved list, '
            'or an existing watch-area (saved place) name; never '
            'an invented place',
      ),
      'arrive_by_hour': BrainFieldSpec(
        BrainFieldType.hour,
        hint: '24-hour arrive-by time; omit if the driver gave none',
      ),
      'arrive_by_minute': BrainFieldSpec(BrainFieldType.minute),
      'day': BrainFieldSpec(
        BrainFieldType.day,
        hint: '"today" or "tomorrow"; omit for the next occurrence',
      ),
      'stops': BrainFieldSpec(
        BrainFieldType.cameraList,
        hint:
            'list of real camera names to pass on the way, '
            'at most $kBrainMaxPlanStops, in order',
      ),
      'drive_minutes': BrainFieldSpec(
        BrainFieldType.driveMinutes,
        hint:
            'only if the driver stated the drive time; '
            'otherwise omit and the phone estimates it',
      ),
    },
    summary:
        'Plan a drive to a saved place/camera area: departure '
        'time and camera approach from hourly estimates, then '
        'confirm to set a departure alert. Redunator advises; '
        'Maps navigates.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.setDepartureAlert,
    wire: 'set_departure_alert',
    consequential: true,
    fields: {
      'destination': BrainFieldSpec(
        BrainFieldType.destination,
        required: true,
        hint:
            'a real camera name from the candidates/saved list, '
            'or an existing watch-area (saved place) name',
      ),
      'arrive_by_hour': BrainFieldSpec(BrainFieldType.hour),
      'arrive_by_minute': BrainFieldSpec(BrainFieldType.minute),
      'day': BrainFieldSpec(
        BrainFieldType.day,
        hint: '"today" or "tomorrow"; omit for the next occurrence',
      ),
      'stops': BrainFieldSpec(
        BrainFieldType.cameraList,
        hint:
            'list of real camera names to pass on the way, '
            'at most $kBrainMaxPlanStops, in order',
      ),
      'drive_minutes': BrainFieldSpec(
        BrainFieldType.driveMinutes,
        hint: 'only if the driver stated the drive time',
      ),
    },
    summary:
        'Set a departure alert for a drive; the departure time '
        'is computed on the phone from hourly estimates.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.saveRoute,
    wire: 'save_route',
    consequential: true,
    fields: {
      'destination_place': BrainFieldSpec(
        BrainFieldType.place,
        required: true,
        hint:
            'place exactly as the driver named it: a city like '
            'Chicago Heights, an address, a saved place, or a '
            'camera intersection; never coordinates',
      ),
      'origin_place': BrainFieldSpec(
        BrainFieldType.place,
        hint:
            'only if the driver named where the route starts; '
            'omit to start near the driver',
      ),
      'route_name': BrainFieldSpec(
        BrainFieldType.newRouteName,
        hint: 'only if the driver named the route; omit otherwise',
      ),
    },
    summary:
        'Plan a route to a named place, speak the camera '
        'intersections it crosses with their risk, and save it '
        'as a named route after confirmation.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.checkRoute,
    wire: 'check_route',
    consequential: false,
    fields: {
      'route': BrainFieldSpec(
        BrainFieldType.route,
        required: true,
        hint: 'name of an existing saved route',
      ),
    },
    summary: 'Check the camera risk on a saved route.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.renameRoute,
    wire: 'rename_route',
    consequential: true,
    fields: {
      'route': BrainFieldSpec(BrainFieldType.route, required: true),
      'new_name': BrainFieldSpec(BrainFieldType.newRouteName, required: true),
    },
    summary: 'Rename a saved route.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.removeRoute,
    wire: 'remove_route',
    consequential: true,
    fields: {'route': BrainFieldSpec(BrainFieldType.route, required: true)},
    summary: 'Remove a saved route.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.setSetting,
    wire: 'set_setting',
    consequential: true,
    fields: {
      'setting': BrainFieldSpec(
        BrainFieldType.setting,
        required: true,
        hint: 'whitelisted setting name (see summary)',
      ),
      'value': BrainFieldSpec(
        BrainFieldType.settingValue,
        required: true,
        hint: 'allowed value for that setting (see summary)',
      ),
    },
    summary:
        'Change one safe setting after confirmation. '
        'theme: system/light/dark. units: metric/imperial. '
        'map_mode: google/offline. tap_sounds, spoken_alerts, '
        'morning_digest, weekly_digest, background_alerts, '
        'voice_commands, wake_word: on/off. '
        'alert_distance_m: 100/250/500/1000. '
        'risk_threshold_pct: 50/60/70/75/80/90. '
        'brain_provider: none/api/on_device. '
        'brain_preset: gemini/openai/grok/deepseek/openrouter/'
        'groq/ollama/lmstudio. brain_model: model name for the '
        'current preset. brain_local_model: fastest/fast/'
        'balanced/smartest. brain_gpu: off only (never on by '
        'voice — it wedged a phone).',
  ),
  BrainActionSpec(
    kind: BrainActionKind.checkConditions,
    wire: 'check_conditions',
    consequential: false,
    fields: {
      'focus': BrainFieldSpec(
        BrainFieldType.conditionsFocus,
        hint:
            'conditions, weather, traffic, school_zone, or '
            'camera_status; omit for everything',
      ),
      'route': BrainFieldSpec(
        BrainFieldType.route,
        hint: 'scope to this saved route\'s cameras',
      ),
      'camera': BrainFieldSpec(
        BrainFieldType.camera,
        hint: 'scope to this one camera',
      ),
    },
    summary:
        'Live conditions: weather, traffic, school zones, and '
        'camera status, optionally for a saved route or camera.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.cameraStatus,
    wire: 'camera_status',
    consequential: false,
    fields: {
      'camera': BrainFieldSpec(BrainFieldType.camera),
      'route': BrainFieldSpec(
        BrainFieldType.route,
        hint: 'status of this saved route\'s cameras',
      ),
    },
    summary:
        'Reported status of a camera (active, flashing, out of '
        'service, removed, new), or of a saved route\'s cameras.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.reportCamera,
    wire: 'report_camera',
    consequential: true,
    fields: {
      'report_type': BrainFieldSpec(
        BrainFieldType.reportType,
        required: true,
        hint: 'flashing, out, removed, or new',
      ),
      'camera': BrainFieldSpec(
        BrainFieldType.camera,
        hint: 'the real camera, for flashing/out/removed',
      ),
      'place': BrainFieldSpec(
        BrainFieldType.place,
        hint:
            'intersection as the driver named it, for a new '
            'camera; never coordinates',
      ),
    },
    summary:
        'Report a camera flashing, out of service, or removed, '
        'or a new camera at a named intersection. Only the '
        'public camera/intersection is sent, never location.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.watchRoute,
    wire: 'watch_route',
    consequential: true,
    fields: {
      'route': BrainFieldSpec(BrainFieldType.route, required: true),
      'hour': BrainFieldSpec(
        BrainFieldType.hour,
        hint: 'departure hour, 24-hour; omit only if unstated',
      ),
      'minute': BrainFieldSpec(BrainFieldType.minute),
      'weekdays': BrainFieldSpec(
        BrainFieldType.weekdays,
        hint: 'departure days, 1=Monday..7=Sunday; omit if unstated',
      ),
      'lead_minutes': BrainFieldSpec(
        BrainFieldType.leadMinutes,
        hint: 'recheck this many minutes before departure: 15/30/45/60',
      ),
    },
    summary:
        'Watch a saved route: recheck before the departure time '
        'on those days and alert if risk spikes, HIGH cameras '
        'increase, or conditions turn, with a safer-route offer.',
  ),
  BrainActionSpec(
    kind: BrainActionKind.stopRouteWatch,
    wire: 'stop_route_watch',
    consequential: true,
    fields: {'route': BrainFieldSpec(BrainFieldType.route, required: true)},
    summary: 'Stop watching a saved route.',
  ),
];

/// Whitelisted settings the brain may configure, with allowed
/// values. Anything not here — API keys, base URLs, GPU
/// enable, downloads, deletes, purchases, permissions — has
/// no vocabulary path and is dropped by the validator.
/// brain_model is free text checked separately (plain model
/// name, normalized on save).
const Map<String, List<String>> kBrainSettingSpecs = {
  'theme': ['system', 'light', 'dark'],
  'units': ['metric', 'imperial'],
  'map_mode': ['google', 'offline'],
  'tap_sounds': ['on', 'off'],
  'spoken_alerts': ['on', 'off'],
  'morning_digest': ['on', 'off'],
  'weekly_digest': ['on', 'off'],
  'background_alerts': ['on', 'off'],
  'voice_commands': ['on', 'off'],
  'wake_word': ['on', 'off'],
  'alert_distance_m': ['100', '250', '500', '1000'],
  'risk_threshold_pct': ['50', '60', '70', '75', '80', '90'],
  'brain_provider': ['none', 'api', 'on_device'],
  'brain_preset': [
    'gemini',
    'openai',
    'grok',
    'deepseek',
    'openrouter',
    'groq',
    'ollama',
    'lmstudio',
  ],
  'brain_model': [],
  'brain_local_model': ['fastest', 'fast', 'balanced', 'smartest'],
  'brain_gpu': ['off'],
};

/// Spoken label for a whitelisted setting.
String brainSettingLabel(String setting) => switch (setting) {
  'theme' => 'theme',
  'units' => 'units',
  'map_mode' => 'map',
  'tap_sounds' => 'tap sounds',
  'spoken_alerts' => 'spoken alerts',
  'morning_digest' => 'morning digest',
  'weekly_digest' => 'weekly digest',
  'background_alerts' => 'background alerts',
  'voice_commands' => 'voice commands',
  'wake_word' => 'wake word',
  'alert_distance_m' => 'alert distance',
  'risk_threshold_pct' => 'risk alert threshold',
  'brain_provider' => 'brain provider',
  'brain_preset' => 'brain provider preset',
  'brain_model' => 'brain model',
  'brain_local_model' => 'on-device brain tier',
  'brain_gpu' => 'brain GPU',
  _ => setting,
};

BrainActionSpec brainSpecFor(BrainActionKind kind) =>
    kBrainActionSpecs.firstWhere((s) => s.kind == kind);

BrainActionSpec? brainSpecForWire(String wire) {
  for (final s in kBrainActionSpecs) {
    if (s.wire == wire) return s;
  }
  return null;
}

/// One validated intermediate stop (Phase 2): a real camera,
/// canonical name, in the order the driver will pass it.
class BrainStop {
  const BrainStop({required this.cameraId, required this.cameraName});

  final String cameraId;
  final String cameraName;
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
    this.destinationCameraId,
    this.destinationName,
    this.destinationAreaName,
    this.arriveByHour,
    this.arriveByMinute,
    this.stops = const [],
    this.driveMinutes,
    this.destinationPlace,
    this.originPlace,
    this.routeName,
    this.newRouteName,
    this.setting,
    this.settingValue,
    this.conditionsFocus,
    this.reportType,
    this.reportPlace,
    this.weekdays = const [],
    this.leadMinutes,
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

  /// Phase 2 destination, resolved: exactly one of
  /// [destinationCameraId] (a real camera) or
  /// [destinationAreaName] (an existing saved watch area) is
  /// set on departure actions; [destinationName] is the
  /// canonical spoken name either way.
  final String? destinationCameraId;
  final String? destinationName;
  final String? destinationAreaName;

  /// Phase 2 arrive-by time (24-hour), or null when the driver
  /// gave none.
  final int? arriveByHour;
  final int? arriveByMinute;

  /// Phase 2 intermediate stops, validated real cameras.
  final List<BrainStop> stops;

  /// Phase 2 driver-stated drive minutes, range-checked.
  final int? driveMinutes;

  /// Route saving: place text as the driver named it
  /// (validator-checked plain text, resolved on the phone).
  final String? destinationPlace;
  final String? originPlace;

  /// Existing saved-route name, canonical spelling
  /// (check/rename/remove), or the driver-chosen name for a
  /// new route (save_route route_name).
  final String? routeName;

  /// Rename target name.
  final String? newRouteName;

  /// Whitelisted setting + validated value (set_setting).
  final String? setting;
  final String? settingValue;

  /// Conditions topic (check_conditions): conditions / weather /
  /// traffic / school_zone / camera_status.
  final String? conditionsFocus;

  /// Camera report kind (report_camera): flashing / out /
  /// removed / new.
  final String? reportType;

  /// Intersection text for a new-camera report, as named.
  final String? reportPlace;

  /// Route-watch departure days (1 = Monday .. 7 = Sunday),
  /// empty when the driver did not state days.
  final List<int> weekdays;

  /// Route-watch recheck lead minutes, when stated.
  final int? leadMinutes;

  bool get isDeparture =>
      kind == BrainActionKind.planDeparture ||
      kind == BrainActionKind.setDepartureAlert;

  bool get isSaveRoute => kind == BrainActionKind.saveRoute;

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
    if (destinationName != null) 'destination': destinationName,
    if (arriveByHour != null) 'arrive_by_hour': arriveByHour,
    if (arriveByMinute != null) 'arrive_by_minute': arriveByMinute,
    if (stops.isNotEmpty) 'stops': [for (final stop in stops) stop.cameraName],
    if (driveMinutes != null) 'drive_minutes': driveMinutes,
    if (destinationPlace != null) 'destination_place': destinationPlace,
    if (originPlace != null) 'origin_place': originPlace,
    if (routeName != null) 'route': routeName,
    if (newRouteName != null) 'new_name': newRouteName,
    if (setting != null) 'setting': setting,
    if (settingValue != null) 'value': settingValue,
    if (conditionsFocus != null) 'focus': conditionsFocus,
    if (reportType != null) 'report_type': reportType,
    if (reportPlace != null) 'place': reportPlace,
    if (weekdays.isNotEmpty) 'weekdays': weekdays,
    if (leadMinutes != null) 'lead_minutes': leadMinutes,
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
      BrainActionKind.planDeparture =>
        'plan your drive to ${destinationName ?? 'that place'}'
            '${_arriveByLabel()}${_stopsLabel()}',
      BrainActionKind.setDepartureAlert =>
        'set a departure alert for ${destinationName ?? 'that place'}'
            '${_arriveByLabel()}${_stopsLabel()}',
      BrainActionKind.saveRoute =>
        'plan a route to ${destinationPlace ?? 'that place'}'
            '${originPlace == null ? '' : ' from $originPlace'}'
            ' and save its camera intersections'
            '${routeName == null ? '' : ' as $routeName'}',
      BrainActionKind.checkRoute =>
        'check the risk on your ${routeName ?? 'saved'} route',
      BrainActionKind.renameRoute =>
        'rename your ${routeName ?? 'saved'} route to '
            '${newRouteName ?? 'a new name'}',
      BrainActionKind.removeRoute =>
        'remove your ${routeName ?? 'saved'} route',
      BrainActionKind.setSetting =>
        'set ${brainSettingLabel(setting ?? 'setting')} to '
            '${settingValue ?? ''}',
      BrainActionKind.checkConditions => switch (conditionsFocus) {
        'weather' => 'check the weather${_scopeLabel()}',
        'traffic' => 'check traffic${_scopeLabel()}',
        'school_zone' => 'check school zones${_scopeLabel()}',
        'camera_status' => 'check camera status${_scopeLabel()}',
        _ => 'check live conditions${_scopeLabel()}',
      },
      BrainActionKind.cameraStatus =>
        routeName != null
            ? 'check the camera status on your $routeName route'
            : 'check whether $cam is working',
      BrainActionKind.reportCamera => switch (reportType) {
        'flashing' => 'report $cam as flashing',
        'out' => 'report $cam as out of service',
        'removed' => 'report $cam as removed',
        'new' =>
          'report a new camera at ${reportPlace ?? cameraName ?? 'that intersection'}',
        _ => 'report a camera',
      },
      BrainActionKind.watchRoute =>
        'watch your ${routeName ?? 'saved'} route, leaving '
            '${spokenTime(hour ?? 7, minute ?? 0)} on '
            '${_weekdaysLabel()}, and warn you '
            '${leadMinutes ?? 30} minutes before if it gets riskier',
      BrainActionKind.stopRouteWatch =>
        'stop watching your ${routeName ?? 'saved'} route',
    };
  }

  String _scopeLabel() {
    if (routeName != null) return ' on your $routeName route';
    if (cameraName != null) return ' at $cameraName';
    return '';
  }

  String _weekdaysLabel() {
    if (weekdays.isEmpty) return 'weekdays';
    const names = [
      'Mondays',
      'Tuesdays',
      'Wednesdays',
      'Thursdays',
      'Fridays',
      'Saturdays',
      'Sundays',
    ];
    if (weekdays.length == 7) return 'every day';
    if (weekdays.length == 5 &&
        weekdays.toSet().containsAll(const {1, 2, 3, 4, 5})) {
      return 'weekdays';
    }
    if (weekdays.length == 2 && weekdays.toSet().containsAll(const {6, 7})) {
      return 'weekends';
    }
    final sorted = [...weekdays]..sort();
    return sorted.map((d) => names[d - 1]).join(', ');
  }

  String _arriveByLabel() => arriveByHour == null
      ? ''
      : ', arriving by ${spokenTime(arriveByHour!, arriveByMinute ?? 0)}'
            '${day == null ? '' : ' $day'}';

  String _stopsLabel() => stops.isEmpty
      ? ''
      : ', via ${stops.map((s) => s.cameraName).join(', then ')}';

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
    this.savedRouteNames = const [],
    this.now,
  });

  /// The actual camera list (red-light + speed).
  final List<({String cameraId, String intersection})> cameras;

  /// Camera ids currently saved (remove_saved_camera must name
  /// one of these).
  final Set<String> savedCameraIds;

  /// Existing watch-area names (stop_watch must name one;
  /// a Phase 2 destination may name one as a saved place).
  final List<String> watchAreaNames;

  /// Existing saved-route names (check/rename/remove must
  /// name one; a new route name must not collide).
  final List<String> savedRouteNames;

  /// Validation clock (Phase 2 past-time rejection). Injected
  /// by the service/tests; defaults to the real clock.
  final DateTime? now;

  DateTime get effectiveNow => now ?? DateTime.now();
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
  String? destinationCameraId;
  String? destinationName;
  String? destinationAreaName;
  int? arriveByHour;
  int? arriveByMinute;
  var stops = const <BrainStop>[];
  int? driveMinutes;
  String? destinationPlace;
  String? originPlace;
  String? routeName;
  String? newRouteName;
  String? setting;
  String? settingValue;
  String? conditionsFocus;
  String? reportType;
  String? reportPlace;
  var weekdays = const <int>[];
  int? leadMinutes;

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
          final near = matchCameras(
            value,
            context.cameras,
            limit: 1,
            floor: 0.2,
          );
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
            drop(label, '"$field" must be a whole number from 0 to 23'),
          );
        }
        if (field == 'arrive_by_hour') {
          arriveByHour = h;
        } else {
          hour = h;
        }
      case BrainFieldType.minute:
        final m = _asInt(value);
        if (m == null || m < 0 || m > 59) {
          return (
            null,
            drop(label, '"$field" must be a whole number from 0 to 59'),
          );
        }
        if (field == 'arrive_by_minute') {
          arriveByMinute = m;
        } else {
          minute = m;
        }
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
      case BrainFieldType.destination:
        if (value is! String || value.trim().isEmpty) {
          return (
            null,
            drop(label, '"destination" must be a camera or saved-area name'),
          );
        }
        // A saved place (watch area) first when it matches
        // exactly: the driver named their place, not the
        // camera that happens to share its name. Then a real
        // camera (exact / id / confident fuzzy, same rule as
        // every camera field). Then a fuzzy area match.
        final exactArea = _resolveAreaExact(value, context.watchAreaNames);
        final resolvedCamera = exactArea == null
            ? _resolveCamera(value, context)
            : null;
        final fuzzyArea =
            exactArea == null &&
                resolvedCamera == null &&
                normalizeCameraName(value).split(' ').length >= 2
            ? _resolveArea(value, context.watchAreaNames)
            : null;
        if (exactArea != null || fuzzyArea != null) {
          destinationAreaName = exactArea ?? fuzzyArea;
          destinationName = destinationAreaName;
        } else if (resolvedCamera != null) {
          destinationCameraId = resolvedCamera.cameraId;
          destinationName = resolvedCamera.intersection;
        } else {
          // Unknown destination: dropped and reported with the
          // closest real camera, never invented or guessed.
          final near = matchCameras(
            value,
            context.cameras,
            limit: 1,
            floor: 0.2,
          );
          final hint = near.isEmpty
              ? ''
              : ' (closest real camera: ${near.first.intersection})';
          final areas = context.watchAreaNames.isEmpty
              ? ''
              : '; saved areas are: ${context.watchAreaNames.join(', ')}';
          return (
            null,
            drop(
              label,
              'no real camera or saved area matches '
              '"${_sanitizeLabel(value)}"$hint$areas',
            ),
          );
        }
      case BrainFieldType.cameraList:
        if (value is! List) {
          return (null, drop(label, '"stops" must be a list of camera names'));
        }
        if (value.length > kBrainMaxPlanStops) {
          return (
            null,
            drop(
              label,
              'at most $kBrainMaxPlanStops stops in one spoken plan; '
              'it proposed ${value.length}',
            ),
          );
        }
        final resolvedStops = <BrainStop>[];
        for (final entry in value) {
          if (entry is! String || entry.trim().isEmpty) {
            return (null, drop(label, 'every stop must be a camera name'));
          }
          final resolved = _resolveCamera(entry, context);
          if (resolved == null) {
            final near = matchCameras(
              entry,
              context.cameras,
              limit: 1,
              floor: 0.2,
            );
            final hint = near.isEmpty
                ? ''
                : ' (closest real camera: ${near.first.intersection})';
            return (
              null,
              drop(
                label,
                'no real camera matches stop '
                '"${_sanitizeLabel(entry)}"$hint',
              ),
            );
          }
          if (resolvedStops.any((s) => s.cameraId == resolved.cameraId)) {
            return (
              null,
              drop(label, 'stop ${resolved.intersection} is listed twice'),
            );
          }
          resolvedStops.add(
            BrainStop(
              cameraId: resolved.cameraId,
              cameraName: resolved.intersection,
            ),
          );
        }
        stops = resolvedStops;
      case BrainFieldType.place:
        final place = _validatePlaceText(value);
        if (place == null) {
          return (
            null,
            drop(
              label,
              '"$field" must be a plain place name as the driver '
              'said it, not coordinates or a link',
            ),
          );
        }
        if (field == 'origin_place') {
          originPlace = place;
        } else if (field == 'place') {
          reportPlace = place;
        } else {
          destinationPlace = place;
        }
      case BrainFieldType.route:
        if (value is! String || value.trim().isEmpty) {
          return (null, drop(label, '"route" must be a saved-route name'));
        }
        final resolved = _resolveArea(value, context.savedRouteNames);
        if (resolved == null) {
          final known = context.savedRouteNames.isEmpty
              ? 'you have no saved routes yet'
              : 'saved routes are: ${context.savedRouteNames.join(', ')}';
          return (
            null,
            drop(
              label,
              'there is no saved route called '
              '"${_sanitizeLabel(value)}"; $known',
            ),
          );
        }
        routeName = resolved;
      case BrainFieldType.newRouteName:
        final name = _validateRouteName(value);
        if (name == null) {
          return (
            null,
            drop(label, '"$field" must be a short plain route name'),
          );
        }
        if (field == 'route_name') {
          routeName = name;
        } else {
          newRouteName = name;
        }
      case BrainFieldType.setting:
        if (value is! String ||
            !kBrainSettingSpecs.containsKey(value.trim().toLowerCase())) {
          return (
            null,
            drop(
              label,
              '"setting" must be a whitelisted setting: '
              '${kBrainSettingSpecs.keys.join(', ')}. Keys, URLs, '
              'GPU-on, downloads and purchases cannot be set by voice',
            ),
          );
        }
        setting = value.trim().toLowerCase();
      case BrainFieldType.settingValue:
        // Checked after the loop, against the chosen setting.
        if (value is! String && value is! num) {
          return (null, drop(label, '"value" must be a plain value'));
        }
        settingValue = value.toString().trim().toLowerCase();
      case BrainFieldType.driveMinutes:
        final d = _asInt(value);
        if (d == null ||
            d < kBrainMinDriveMinutes ||
            d > kBrainMaxDriveMinutes) {
          return (
            null,
            drop(
              label,
              'drive_minutes must be a whole number from '
              '$kBrainMinDriveMinutes to $kBrainMaxDriveMinutes, '
              'and only when the driver stated it',
            ),
          );
        }
        driveMinutes = d;
      case BrainFieldType.conditionsFocus:
        final focus = value.toString().trim().toLowerCase().replaceAll(
          RegExp(r'[\s-]+'),
          '_',
        );
        if (!const {
          'conditions',
          'weather',
          'traffic',
          'school_zone',
          'camera_status',
        }.contains(focus)) {
          return (
            null,
            drop(
              label,
              'focus must be conditions, weather, traffic, '
              'school_zone, or camera_status',
            ),
          );
        }
        conditionsFocus = focus;
      case BrainFieldType.reportType:
        final type = value.toString().trim().toLowerCase().replaceAll(
          RegExp(r'[\s-]+'),
          '_',
        );
        final normalized = switch (type) {
          'flashing' || 'flash' => 'flashing',
          'out' || 'out_of_service' || 'down' || 'broken' || 'dark' => 'out',
          'removed' || 'gone' || 'missing' => 'removed',
          'new' || 'new_camera' => 'new',
          _ => null,
        };
        if (normalized == null) {
          return (
            null,
            drop(label, 'report_type must be flashing, out, removed, or new'),
          );
        }
        reportType = normalized;
      case BrainFieldType.weekdays:
        final parsed = _parseWeekdays(value);
        if (parsed == null) {
          return (
            null,
            drop(
              label,
              'weekdays must be a list of day numbers 1-7 '
              '(1=Monday) or day names',
            ),
          );
        }
        weekdays = parsed;
      case BrainFieldType.leadMinutes:
        final lead = _asInt(value);
        if (lead == null || !const [15, 30, 45, 60].contains(lead)) {
          return (
            null,
            drop(label, 'lead_minutes must be one of 15, 30, 45, 60'),
          );
        }
        leadMinutes = lead;
    }
  }

  // State-dependent checks the field types cannot express.
  if (spec.kind == BrainActionKind.removeSavedCamera &&
      cameraId != null &&
      !context.savedCameraIds.contains(cameraId)) {
    return (null, drop(label, '$cameraName is not in your saved cameras'));
  }
  if (destinationCameraId != null &&
      stops.any((s) => s.cameraId == destinationCameraId)) {
    return (null, drop(label, 'the destination is also listed as a stop'));
  }
  // Phase 2 past-time rejection: an explicit "today" arrive-by
  // that has already passed is invalid (dropped for repair),
  // never silently moved. With no day given, a passed time
  // means tomorrow — the executor resolves it and the spoken
  // plan labels it tomorrow, so nothing is hidden.
  if (arriveByHour != null && day == 'today') {
    final now = context.effectiveNow;
    final arriveBy = DateTime(
      now.year,
      now.month,
      now.day,
      arriveByHour,
      arriveByMinute ?? 0,
    );
    if (!arriveBy.isAfter(now)) {
      return (
        null,
        drop(
          label,
          'arrive-by ${spokenTime(arriveByHour, arriveByMinute ?? 0)} '
          'today is already past',
        ),
      );
    }
  }
  if (spec.kind == BrainActionKind.setSetting) {
    final allowed = kBrainSettingSpecs[setting] ?? const [];
    if (setting == 'brain_model') {
      final model = settingValue ?? '';
      if (!RegExp(r'^[a-z0-9][a-z0-9._:/-]{1,63}$').hasMatch(model)) {
        return (null, drop(label, 'brain_model must be a plain model name'));
      }
    } else if (!allowed.contains(settingValue)) {
      return (
        null,
        drop(
          label,
          '$setting must be one of: ${allowed.join(', ')}'
          '${setting == 'brain_gpu' ? ' (GPU is never turned on by voice)' : ''}',
        ),
      );
    }
  }
  // Route-name collisions: a new or renamed route may not
  // take another saved route's name (check_route would become
  // ambiguous). Renaming a route to its own name is a no-op
  // the executor reports honestly.
  final claimedName = spec.kind == BrainActionKind.saveRoute
      ? routeName
      : newRouteName;
  if (claimedName != null &&
      context.savedRouteNames.any(
        (n) =>
            normalizeCameraName(n) == normalizeCameraName(claimedName) &&
            normalizeCameraName(n) != normalizeCameraName(routeName ?? ''),
      )) {
    return (
      null,
      drop(label, 'you already have a saved route called $claimedName'),
    );
  }
  if (arriveByMinute != null && arriveByHour == null) {
    return (null, drop(label, '"arrive_by_minute" without "arrive_by_hour"'));
  }
  // Conditions scope: a route or a camera, never both (the spoken
  // answer names one scope; two would be ambiguous).
  if ((spec.kind == BrainActionKind.checkConditions ||
          spec.kind == BrainActionKind.cameraStatus) &&
      routeName != null &&
      cameraId != null) {
    return (null, drop(label, 'name a route or a camera, not both'));
  }
  // Camera reports must point at something real: an existing
  // camera for flashing/out/removed, a named intersection (or a
  // real camera) for a new one. A report about nowhere is dropped,
  // never sent.
  if (spec.kind == BrainActionKind.reportCamera) {
    if (reportType == 'new') {
      if (cameraId == null && reportPlace == null) {
        return (
          null,
          drop(label, 'a new-camera report needs the intersection name'),
        );
      }
    } else if (cameraId == null) {
      return (
        null,
        drop(label, 'a $reportType report needs a real camera name'),
      );
    }
  }
  if (spec.kind == BrainActionKind.watchRoute &&
      minute != null &&
      hour == null) {
    return (null, drop(label, '"minute" without a departure "hour"'));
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
      destinationCameraId: destinationCameraId,
      destinationName: destinationName,
      destinationAreaName: destinationAreaName,
      arriveByHour: arriveByHour,
      arriveByMinute: arriveByMinute,
      stops: stops,
      driveMinutes: driveMinutes,
      destinationPlace: destinationPlace,
      originPlace: originPlace,
      routeName: routeName,
      newRouteName: newRouteName,
      setting: setting,
      settingValue: settingValue,
      conditionsFocus: conditionsFocus,
      reportType: reportType,
      reportPlace: reportPlace,
      weekdays: weekdays,
      leadMinutes: leadMinutes,
    ),
    null,
  );
}

/// Weekday list from the brain/direct parser: ints 1-7, day names
/// ('monday', 'mon'), or the group words weekdays/weekends/daily.
/// Null when anything is unrecognized or the list is empty.
List<int>? _parseWeekdays(dynamic value) {
  if (value is String) {
    return switch (value.trim().toLowerCase()) {
      'weekdays' || 'weekday' => const [1, 2, 3, 4, 5],
      'weekends' || 'weekend' => const [6, 7],
      'daily' || 'every_day' || 'every day' => const [1, 2, 3, 4, 5, 6, 7],
      _ => null,
    };
  }
  if (value is! List || value.isEmpty || value.length > 7) return null;
  const names = {
    'monday': 1,
    'mon': 1,
    'tuesday': 2,
    'tue': 2,
    'tues': 2,
    'wednesday': 3,
    'wed': 3,
    'thursday': 4,
    'thu': 4,
    'thur': 4,
    'thurs': 4,
    'friday': 5,
    'fri': 5,
    'saturday': 6,
    'sat': 6,
    'sunday': 7,
    'sun': 7,
  };
  final days = <int>{};
  for (final entry in value) {
    final day = entry is num
        ? (entry == entry.roundToDouble() ? entry.toInt() : null)
        : names[entry.toString().trim().toLowerCase()];
    if (day == null || day < 1 || day > 7) return null;
    days.add(day);
  }
  return days.toList()..sort();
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

/// Exact normalized watch-area match only (Phase 2 destination
/// resolution prefers the driver's saved place over a camera
/// sharing its name, but only on an exact match).
String? _resolveAreaExact(String name, List<String> areaNames) {
  final wanted = normalizeCameraName(name);
  if (wanted.isEmpty) return null;
  for (final area in areaNames) {
    if (normalizeCameraName(area) == wanted) return area;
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

/// Compact vocabulary for the on-device brain: same specs,
/// no summaries/hints. Prefill is paid token by token on the
/// phone CPU, so the local prompt carries only what the model
/// needs to emit the JSON shape; the validator is unchanged.
String brainVocabularyPromptCompact() {
  final lines = <String>[];
  for (final spec in kBrainActionSpecs) {
    final fields = spec.fields.entries
        .map((e) => e.value.required ? '${e.key}*' : e.key)
        .join(',');
    lines.add('${spec.wire}($fields)');
  }
  return lines.join('\n');
}

/// Plain place text only: letters, digits, spaces and the
/// punctuation addresses actually use. URLs, coordinate pairs,
/// and control characters are rejected — the phone geocodes
/// the driver's words, it never follows brain-supplied links
/// or coordinates.
String? _validatePlaceText(dynamic value) {
  if (value is! String) return null;
  final text = value.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (text.length < 2 || text.length > 80) return null;
  if (text.contains('://') || text.contains('@')) return null;
  if (!RegExp(r"^[A-Za-z0-9 .,'&/#-]+$").hasMatch(text)) return null;
  if (RegExp(r'^-?\d+\.\d+\s*[, ]\s*-?\d+\.\d+$').hasMatch(text)) {
    return null;
  }
  if (!RegExp(r'[A-Za-z]').hasMatch(text)) return null;
  return text;
}

/// Short plain route name, spoken back verbatim.
String? _validateRouteName(dynamic value) {
  if (value is! String) return null;
  final text = value.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (text.length < 2 || text.length > 48) return null;
  if (!RegExp(r"^[A-Za-z0-9 .,'&-]+$").hasMatch(text)) return null;
  if (!RegExp(r'[A-Za-z]').hasMatch(text)) return null;
  return text;
}

String _fieldTypeLabel(BrainFieldType type) => switch (type) {
  BrainFieldType.camera => 'real camera name',
  BrainFieldType.area => 'existing watch-area name',
  BrainFieldType.hour => 'integer 0-23',
  BrainFieldType.minute => 'integer 0-59',
  BrainFieldType.radius => 'integer metres',
  BrainFieldType.day => 'string',
  BrainFieldType.destination => 'real camera or saved-area name',
  BrainFieldType.cameraList => 'list of real camera names',
  BrainFieldType.driveMinutes => 'integer minutes',
  BrainFieldType.place => 'place name as the driver said it',
  BrainFieldType.route => 'existing saved-route name',
  BrainFieldType.newRouteName => 'short plain route name',
  BrainFieldType.setting => 'whitelisted setting name',
  BrainFieldType.settingValue => 'allowed value for that setting',
  BrainFieldType.conditionsFocus => 'conditions topic',
  BrainFieldType.reportType => 'flashing/out/removed/new',
  BrainFieldType.weekdays => 'list of weekday numbers 1-7',
  BrainFieldType.leadMinutes => 'integer minutes',
};
