// Route watch: "watch my Work route, I leave at 7 on weekdays."
//
// The driver enables a watch on a saved route with a departure
// time and days. Before each departure (lead time, default 30
// minutes) Redunator rechecks the route — in the background
// WorkManager run where feasible (15-minute poll, so the check
// lands inside the lead window, not exactly on it) and again when
// the app opens — and alerts only when something actually changed:
// more HIGH cameras than the saved snapshot, a risk spike versus
// the route's typical, a camera on the route reported
// flashing/out/removed/new, school zones active, severe weather,
// or heavy traffic. A clear recheck stays silent (the Saved tab
// shows the last-checked time). Every alert offers the safer
// route: by voice ("say safer route for my Work route") and by tap
// (open the app; the on-open check shows the choice).
//
// Privacy: a recheck sends only the route's public camera ids to
// the backend (batch predictions + /live/conditions). No GPS, no
// route endpoints, no departure schedule leaves the phone — the
// watch itself is stored locally in SharedPreferences, same
// local-first pattern as SavedRouteService.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/client.dart';
import '../api/models.dart';
import '../api/routing.dart';
import 'route_risk.dart';
import 'saved_route_service.dart';

/// Lead times the UI/voice offer, minutes before departure.
const List<int> kRouteWatchLeadOptions = [15, 30, 45, 60];

/// How long after the departure time a missed check still counts
/// as due (app opened just after leaving time, deferred
/// WorkManager run). Past this, the instance is skipped quietly —
/// alerting about a drive already underway helps nobody.
const Duration kRouteWatchGrace = Duration(minutes: 30);

/// One saved route's watch schedule + recheck bookkeeping.
/// [weekdays] uses DateTime.weekday (1 = Monday .. 7 = Sunday).
/// [lastCheckedKey]/[lastAlertedKey] identify a departure instance
/// ('2026-12-29T07:00') so each departure is checked/alerted once,
/// across background runs and app opens.
class RouteWatch {
  const RouteWatch({
    required this.routeId,
    this.enabled = true,
    required this.departureHour,
    this.departureMinute = 0,
    this.weekdays = const {1, 2, 3, 4, 5},
    this.leadMinutes = 30,
    this.lastCheckedKey,
    this.lastCheckedAtIso,
    this.lastAlertedKey,
    this.lastSummary,
  });

  final String routeId;
  final bool enabled;
  final int departureHour;
  final int departureMinute;
  final Set<int> weekdays;
  final int leadMinutes;
  final String? lastCheckedKey;
  final String? lastCheckedAtIso;
  final String? lastAlertedKey;

  /// Last recheck's one-line outcome, shown on the Saved tab.
  final String? lastSummary;

  RouteWatch copyWith({
    bool? enabled,
    int? departureHour,
    int? departureMinute,
    Set<int>? weekdays,
    int? leadMinutes,
    String? lastCheckedKey,
    String? lastCheckedAtIso,
    String? lastAlertedKey,
    String? lastSummary,
  }) => RouteWatch(
    routeId: routeId,
    enabled: enabled ?? this.enabled,
    departureHour: departureHour ?? this.departureHour,
    departureMinute: departureMinute ?? this.departureMinute,
    weekdays: weekdays ?? this.weekdays,
    leadMinutes: leadMinutes ?? this.leadMinutes,
    lastCheckedKey: lastCheckedKey ?? this.lastCheckedKey,
    lastCheckedAtIso: lastCheckedAtIso ?? this.lastCheckedAtIso,
    lastAlertedKey: lastAlertedKey ?? this.lastAlertedKey,
    lastSummary: lastSummary ?? this.lastSummary,
  );

  Map<String, dynamic> toJson() => {
    'route_id': routeId,
    'enabled': enabled,
    'departure_hour': departureHour,
    'departure_minute': departureMinute,
    'weekdays': weekdays.toList()..sort(),
    'lead_minutes': leadMinutes,
    if (lastCheckedKey != null) 'last_checked_key': lastCheckedKey,
    if (lastCheckedAtIso != null) 'last_checked_at': lastCheckedAtIso,
    if (lastAlertedKey != null) 'last_alerted_key': lastAlertedKey,
    if (lastSummary != null) 'last_summary': lastSummary,
  };

  /// Tolerant reader, same rule as SavedRoute: one damaged entry
  /// must not take the whole watch list down.
  factory RouteWatch.fromJson(Map<String, dynamic> json) {
    int int_(String key, int fallback) =>
        (json[key] as num?)?.toInt() ?? fallback;
    final days = ((json['weekdays'] as List?) ?? const [])
        .whereType<num>()
        .map((d) => d.toInt())
        .where((d) => d >= 1 && d <= 7)
        .toSet();
    return RouteWatch(
      routeId: (json['route_id'] ?? json['routeId'] ?? '').toString(),
      enabled: json['enabled'] != false,
      departureHour: int_('departure_hour', 7).clamp(0, 23),
      departureMinute: int_('departure_minute', 0).clamp(0, 59),
      weekdays: days.isEmpty ? const {1, 2, 3, 4, 5} : days,
      leadMinutes: int_('lead_minutes', 30).clamp(5, 120),
      lastCheckedKey: json['last_checked_key']?.toString(),
      lastCheckedAtIso: json['last_checked_at']?.toString(),
      lastAlertedKey: json['last_alerted_key']?.toString(),
      lastSummary: json['last_summary']?.toString(),
    );
  }

  /// "7:00 AM, Mon–Fri" / "6:30 PM, every day" for UI and speech.
  String get scheduleLabel {
    final h12 = departureHour % 12 == 0 ? 12 : departureHour % 12;
    final ampm = departureHour < 12 ? 'AM' : 'PM';
    final time = '$h12:${departureMinute.toString().padLeft(2, '0')} $ampm';
    return '$time, ${weekdaysLabel(weekdays)}';
  }

  static String weekdaysLabel(Set<int> days) {
    const names = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    if (days.length == 7) return 'every day';
    if (days.containsAll(const {1, 2, 3, 4, 5}) && days.length == 5) {
      return 'weekdays';
    }
    if (days.containsAll(const {6, 7}) && days.length == 2) {
      return 'weekends';
    }
    final sorted = days.toList()..sort();
    return sorted.map((d) => names[d - 1]).join(', ');
  }

  @override
  bool operator ==(Object other) =>
      other is RouteWatch &&
      other.routeId == routeId &&
      other.enabled == enabled &&
      other.departureHour == departureHour &&
      other.departureMinute == departureMinute &&
      setEquals(other.weekdays, weekdays) &&
      other.leadMinutes == leadMinutes &&
      other.lastCheckedKey == lastCheckedKey &&
      other.lastAlertedKey == lastAlertedKey;

  @override
  int get hashCode => Object.hash(
    routeId,
    enabled,
    departureHour,
    departureMinute,
    Object.hashAllUnordered(weekdays),
    leadMinutes,
    lastCheckedKey,
    lastAlertedKey,
  );
}

/// Identity of one departure instance, for once-per-departure
/// check/alert dedupe.
String routeWatchInstanceKey(DateTime departure) =>
    '${departure.year.toString().padLeft(4, '0')}-'
    '${departure.month.toString().padLeft(2, '0')}-'
    '${departure.day.toString().padLeft(2, '0')}T'
    '${departure.hour.toString().padLeft(2, '0')}:'
    '${departure.minute.toString().padLeft(2, '0')}';

/// The departure instance a check at [now] belongs to: today's
/// departure when today is a watch day and [now] is inside
/// [departure - lead, departure + grace], else null. A departure
/// just after midnight can belong to yesterday's watch day when
/// the lead window starts the night before — handled by also
/// testing tomorrow's instance.
DateTime? routeWatchDueDeparture(RouteWatch watch, DateTime now) {
  if (!watch.enabled) return null;
  for (final offset in const [0, 1]) {
    final day = DateTime(now.year, now.month, now.day + offset);
    if (!watch.weekdays.contains(day.weekday)) continue;
    final departure = DateTime(
      day.year,
      day.month,
      day.day,
      watch.departureHour,
      watch.departureMinute,
    );
    final windowStart = departure.subtract(
      Duration(minutes: watch.leadMinutes),
    );
    final windowEnd = departure.add(kRouteWatchGrace);
    if (!now.isBefore(windowStart) && !now.isAfter(windowEnd)) {
      return departure;
    }
  }
  return null;
}

/// True when [watch] should be rechecked at [now]: inside the lead
/// window of a departure instance not yet checked.
bool routeWatchIsDue(RouteWatch watch, DateTime now) {
  final departure = routeWatchDueDeparture(watch, now);
  if (departure == null) return false;
  return watch.lastCheckedKey != routeWatchInstanceKey(departure);
}

/// Next departure strictly after [now] (for "next check" labels).
DateTime? routeWatchNextDeparture(RouteWatch watch, DateTime now) {
  if (!watch.enabled) return null;
  for (var offset = 0; offset <= 7; offset++) {
    final day = DateTime(now.year, now.month, now.day + offset);
    if (!watch.weekdays.contains(day.weekday)) continue;
    final departure = DateTime(
      day.year,
      day.month,
      day.day,
      watch.departureHour,
      watch.departureMinute,
    );
    if (departure.isAfter(now)) return departure;
  }
  return null;
}

/// Persisted route watches, keyed by saved-route id. Local only.
class RouteWatchService extends ChangeNotifier {
  RouteWatchService();

  static const String prefsKey = 'route_watches';

  /// Reads persisted watches without an instance (background
  /// isolate). [] on missing/corrupt data.
  static List<RouteWatch> readPersisted(SharedPreferences prefs) {
    final raw = prefs.getString(prefsKey);
    if (raw == null) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((e) => RouteWatch.fromJson(e.cast<String, dynamic>()))
          .where((w) => w.routeId.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> writePersisted(
    SharedPreferences prefs,
    List<RouteWatch> watches,
  ) => prefs.setString(
    prefsKey,
    jsonEncode(watches.map((w) => w.toJson()).toList()),
  );

  /// True when any enabled watch exists — the background task
  /// registers for route watch even without Pro, because the
  /// driver explicitly asked to be warned before leaving.
  static bool hasEnabledWatch(SharedPreferences prefs) =>
      readPersisted(prefs).any((w) => w.enabled);

  List<RouteWatch> _watches = [];

  List<RouteWatch> get watches => List.unmodifiable(_watches);

  RouteWatch? watchFor(String routeId) {
    for (final watch in _watches) {
      if (watch.routeId == routeId) return watch;
    }
    return null;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _watches = readPersisted(prefs);
    notifyListeners();
  }

  /// Create or replace the watch for [watch.routeId]. Bookkeeping
  /// (last checked/alerted) is preserved when the schedule itself
  /// is unchanged, so re-saving the same watch cannot re-alert.
  Future<RouteWatch> setWatch(RouteWatch watch) async {
    final existing = watchFor(watch.routeId);
    final merged = existing == null
        ? watch
        : watch.copyWith(
            lastCheckedKey: watch.lastCheckedKey ?? existing.lastCheckedKey,
            lastCheckedAtIso:
                watch.lastCheckedAtIso ?? existing.lastCheckedAtIso,
            lastAlertedKey: watch.lastAlertedKey ?? existing.lastAlertedKey,
            lastSummary: watch.lastSummary ?? existing.lastSummary,
          );
    _watches = [
      for (final w in _watches)
        if (w.routeId != watch.routeId) w,
      merged,
    ];
    await _persist();
    notifyListeners();
    return merged;
  }

  Future<bool> removeWatch(String routeId) async {
    final before = _watches.length;
    _watches = _watches.where((w) => w.routeId != routeId).toList();
    if (_watches.length == before) return false;
    await _persist();
    notifyListeners();
    return true;
  }

  /// Move a watch to a replacement route (safer-route swap keeps
  /// the driver's departure schedule on the new route).
  Future<void> transferWatch(String fromRouteId, String toRouteId) async {
    final watch = watchFor(fromRouteId);
    if (watch == null) return;
    await removeWatch(fromRouteId);
    await setWatch(
      RouteWatch(
        routeId: toRouteId,
        enabled: watch.enabled,
        departureHour: watch.departureHour,
        departureMinute: watch.departureMinute,
        weekdays: watch.weekdays,
        leadMinutes: watch.leadMinutes,
      ),
    );
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await writePersisted(prefs, _watches);
  }
}

/// Outcome of one route-watch recheck.
class RouteWatchAssessment {
  const RouteWatchAssessment({
    required this.route,
    required this.departure,
    required this.reasons,
    required this.highCount,
    required this.baselineHighCount,
    required this.conditionsAvailable,
    this.saferComparison,
  });

  final SavedRoute route;
  final DateTime departure;

  /// Plain reasons to warn, empty = clear. Deterministic text.
  final List<String> reasons;
  final int highCount;
  final int baselineHighCount;
  final bool conditionsAvailable;

  /// "Safer route exists: ..." when a materially safer
  /// alternative was found during the recheck.
  final String? saferComparison;

  bool get shouldAlert => reasons.isNotEmpty;

  String get title => 'Route watch: ${route.name}';

  /// Notification / dialog body. Always ends with the safer-route
  /// offer (voice + tap), never a silent swap.
  String get body {
    final head = reasons.join(' ');
    final safer = saferComparison == null
        ? 'Open Redunator and say "safer route for my ${route.name} '
              'route", or tap Saved routes to check for a safer way.'
        : '$saferComparison Open Redunator to switch by tap, or say '
              '"safer route for my ${route.name} route".';
    return '$head $safer';
  }

  /// One-line outcome for the Saved tab / last-summary record.
  String get summary => shouldAlert
      ? reasons.first
      : 'Clear at last check: $highCount high-risk '
            'camera${highCount == 1 ? '' : 's'} on the route.';
}

/// Pure assessment: saved snapshot vs fresh predictions +
/// conditions. Alert when HIGH count grew, total predicted risk
/// spiked versus the route's typical, a route camera's status
/// needs attention, school zones are active, weather is severe,
/// or traffic is heavy. Missing predictions/conditions simply
/// contribute no reasons — never invented warnings.
RouteWatchAssessment assessRouteWatch({
  required SavedRoute route,
  required DateTime departure,
  required Map<String, Prediction> predictions,
  LiveConditions? conditions,
  String? saferComparison,
}) {
  final reasons = <String>[];
  final baselineHigh = route.cameras
      .where((c) => c.band.toUpperCase() == 'HIGH')
      .length;
  final fresh = [
    for (final c in route.cameras)
      if (predictions[c.cameraId] != null) predictions[c.cameraId]!,
  ];
  final highNow = fresh.where((p) => p.riskLevel == 'HIGH').length;

  if (fresh.isNotEmpty && highNow > baselineHigh) {
    final newlyHigh = [
      for (final c in route.cameras)
        if (c.band.toUpperCase() != 'HIGH' &&
            predictions[c.cameraId]?.riskLevel == 'HIGH')
          predictions[c.cameraId]!.intersection ?? c.name,
    ];
    reasons.add(
      'Your ${route.name} route now has $highNow high-risk '
      'camera${highNow == 1 ? '' : 's'}, up from $baselineHigh '
      'when you saved it'
      '${newlyHigh.isEmpty ? '' : ' — newly high: ${newlyHigh.take(3).join(', ')}'}.',
    );
  }

  // Risk spike: today's total predicted tickets across the route
  // versus its typical total (snapshot score x 35, the backend's
  // score scale). Same 1.5x spirit as the saved-camera spike rule,
  // with a floor so tiny routes do not cry wolf.
  final typicalTotal = route.cameras.fold(0.0, (s, c) => s + c.score * 35);
  final todayTotal = fresh.fold(0.0, (s, p) => s + p.dailyPrediction);
  if (fresh.length == route.cameras.length &&
      typicalTotal >= 4 &&
      todayTotal >= typicalTotal * 1.5 &&
      todayTotal - typicalTotal >= 3) {
    reasons.add(
      'Risk on your ${route.name} route is spiking: about '
      '${todayTotal.round()} tickets expected across its cameras '
      'today, versus a typical ${typicalTotal.round()}.',
    );
  }

  if (conditions != null && conditions.available) {
    for (final status in conditions.attentionFor(
      route.cameras.map((c) => c.cameraId),
    )) {
      final name = status.intersection.isEmpty
          ? route.cameras
                .firstWhere(
                  (c) => c.cameraId == status.cameraId,
                  orElse: () => SavedRouteCamera(
                    cameraId: status.cameraId,
                    name: 'a camera on your route',
                    band: '',
                    score: 0,
                  ),
                )
                .name
          : status.intersection;
      reasons.add('$name is reported ${status.kind.label}.');
    }
    if (conditions.schoolZone.active == true) {
      reasons.add(
        'School zones are active — speed cameras ticket hardest '
        'on school days.',
      );
    }
    if (conditions.weather.isSevere) {
      final line = conditions.weather.spokenLine;
      reasons.add('Weather warning${line == null ? '' : ': $line'}.');
    }
    if (conditions.traffic.isHeavy) {
      final line = conditions.traffic.spokenLine;
      reasons.add('Traffic warning${line == null ? '' : ': $line'}.');
    }
    for (final advisory in conditions.advisories.take(2)) {
      reasons.add(advisory.endsWith('.') ? advisory : '$advisory.');
    }
  }

  return RouteWatchAssessment(
    route: route,
    departure: departure,
    reasons: reasons,
    highCount: highNow,
    baselineHighCount: baselineHigh,
    conditionsAvailable: conditions?.available ?? false,
    saferComparison: saferComparison,
  );
}

/// Safer-alternative comparison for a saved route, reusing the
/// same materially-safer rule as check_route. Null when none, or
/// when routing/camera data is unavailable (offline recheck still
/// alerts on risk/conditions alone).
Future<String?> saferComparisonForSavedRoute({
  required SavedRoute route,
  required Future<List<Intersection>> Function() cameras,
  required Future<List<RouteResult>> Function(LatLngPoint, LatLngPoint)
  routesBetween,
}) async {
  try {
    final all = await cameras();
    final routes = await routesBetween(
      LatLngPoint(route.originLat, route.originLng),
      LatLngPoint(route.destinationLat, route.destinationLng),
    );
    final original = RouteRiskOption(
      route: RouteResult(
        points: const [],
        distanceM: route.distanceM,
        durationS: route.durationS,
        source: route.source,
      ),
      cameras: [
        for (final c in route.cameras)
          all.firstWhere(
            (cam) => cam.cameraId == c.cameraId,
            orElse: () => Intersection(
              cameraId: c.cameraId,
              intersection: c.name,
              latitude: null,
              longitude: null,
              typicalWeekdayPred: 0,
              typicalWeekendPred: 0,
              typicalWeekdayBand: c.band,
              typicalWeekendBand: c.band,
              typicalWeekdayScore: c.score,
              typicalWeekendScore: c.score,
              actualTestMean: null,
              camMeanPreTest: null,
            ),
          ),
      ],
      highCount: route.cameras
          .where((c) => c.band.toUpperCase() == 'HIGH')
          .length,
      totalScore: route.cameras.fold(0.0, (s, c) => s + c.score),
    );
    final safer = recommendSaferRoute(original, [
      for (final alt in routes) scoreRouteOption(alt, all),
    ]);
    if (safer == null) return null;
    return saferRouteComparison(original, safer);
  } catch (_) {
    return null;
  }
}

/// Runs due route-watch rechecks against persisted state. Shared
/// by the background WorkManager run and the on-open check; the
/// caller supplies how an alert is delivered (notification in the
/// background, dialog + speech on open). Never throws: a failed
/// recheck leaves the instance unchecked so the next run retries
/// inside the window.
class RouteWatchChecker {
  RouteWatchChecker({
    required this.client,
    this.saferComparison,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final RedunatorApiClient client;

  /// Optional safer-route lookup, run only when an alert fires
  /// (routing costs a network call; clear checks stay cheap).
  final Future<String?> Function(SavedRoute route)? saferComparison;
  final DateTime Function() _now;

  /// Checks every due watch. [onAlert] is called once per
  /// alerting departure instance (deduped via lastAlertedKey,
  /// recorded before delivery so a crash cannot double-alert).
  /// Returns the assessments run, alerting or clear.
  Future<List<RouteWatchAssessment>> runDueChecks({
    required Future<void> Function(RouteWatchAssessment assessment) onAlert,
    bool force = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final watches = RouteWatchService.readPersisted(prefs);
    if (watches.isEmpty) return const [];
    final routes = SavedRouteService.readPersisted(prefs);
    final now = _now();
    final assessments = <RouteWatchAssessment>[];
    var changed = false;

    for (var i = 0; i < watches.length; i++) {
      final watch = watches[i];
      if (!watch.enabled) continue;
      final departure = force
          ? (routeWatchDueDeparture(watch, now) ??
                routeWatchNextDeparture(watch, now))
          : routeWatchDueDeparture(watch, now);
      if (departure == null) continue;
      final key = routeWatchInstanceKey(departure);
      if (!force && watch.lastCheckedKey == key) continue;
      SavedRoute? route;
      for (final r in routes) {
        if (r.id == watch.routeId) route = r;
      }
      if (route == null) continue; // route deleted; watch is inert

      final assessment = await _checkOne(route, departure);
      if (assessment == null) continue; // failed; retry next run
      assessments.add(assessment);

      final shouldAlert = assessment.shouldAlert && watch.lastAlertedKey != key;
      watches[i] = watch.copyWith(
        lastCheckedKey: key,
        lastCheckedAtIso: now.toUtc().toIso8601String(),
        lastAlertedKey: shouldAlert ? key : watch.lastAlertedKey,
        lastSummary: assessment.summary,
      );
      changed = true;
      // Persist before delivering: if delivery crashes the
      // isolate, the dedupe keys still stand.
      await RouteWatchService.writePersisted(prefs, watches);
      if (shouldAlert) {
        try {
          await onAlert(assessment);
        } catch (_) {
          // Delivery is best-effort; the summary is on the
          // Saved tab either way.
        }
      }
    }
    if (changed) await RouteWatchService.writePersisted(prefs, watches);
    return assessments;
  }

  Future<RouteWatchAssessment?> _checkOne(
    SavedRoute route,
    DateTime departure,
  ) async {
    final predictions = <String, Prediction>{};
    if (route.cameras.isNotEmpty) {
      try {
        final batch = await client.predictRiskBatch(
          route.cameras.map((c) => {'camera_id': c.cameraId}).toList(),
        );
        for (final p in batch.results) {
          predictions[p.cameraId] = p;
        }
      } catch (_) {
        return null; // offline: retry inside the window
      }
    }
    LiveConditions? conditions;
    try {
      conditions = await client.getLiveConditions(
        cameraIds: route.cameras.map((c) => c.cameraId).toList(),
      );
    } catch (_) {
      conditions = null; // conditions are additive, never blocking
    }
    var assessment = assessRouteWatch(
      route: route,
      departure: departure,
      predictions: predictions,
      conditions: conditions,
    );
    if (assessment.shouldAlert && saferComparison != null) {
      final comparison = await saferComparison!(route);
      if (comparison != null) {
        assessment = assessRouteWatch(
          route: route,
          departure: departure,
          predictions: predictions,
          conditions: conditions,
          saferComparison: comparison,
        );
      }
    }
    return assessment;
  }
}
