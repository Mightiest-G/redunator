// Redunator AI brain, Phase 1 + Phase 2 planning: executor,
// action log, and undo.
//
// The executor maps VALIDATED actions (brain_action.dart) onto
// the app's existing services through the [BrainHost] seam —
// settings, saved cameras, area watch, digest, risk API —
// reusing them, never duplicating their logic. Every executed
// action is appended to a persisted log with everything needed
// to undo it, so "Freda, undo that" restores the prior state
// even after an app restart. Actions that cannot be undone say
// so honestly instead of pretending.
//
// Spoken results are deterministic text built from real data.
// The brain's own wording is never spoken.
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../api/geocoding.dart';
import '../api/models.dart';
import '../api/routing.dart';
import 'area_watch_service.dart';
import 'brain_action.dart';
import 'brain_planner.dart';
import 'route_risk.dart';
import 'route_watch_service.dart';
import 'saved_route_service.dart';
import 'saved_service.dart';

/// App services the executor may touch, injected so tests fake
/// the host and production wiring (main.dart) supplies the real
/// services. This is the complete list of effects a brain plan
/// can have — there is no other door.
abstract class BrainHost {
  Future<List<Intersection>> cameras();
  Future<Prediction> predict(String cameraId);
  Future<({double latitude, double longitude})?> position();
  List<SavedIntersection> saved();
  Future<void> saveCamera(Intersection camera);
  Future<void> removeSavedCamera(String cameraId);
  ({int hour, int minute}) digestTime();

  /// Sets the digest time AND re-schedules both digests (the
  /// same thing the Settings time picker does).
  Future<void> setDigestTime(int hour, int minute);
  List<WatchArea> watchAreas();
  Future<WatchArea> addWatchArea({
    required String name,
    required double latitude,
    required double longitude,
    required double radiusM,
  });
  Future<void> removeWatchArea(String id);

  /// Schedules a one-off notification; returns its id (for undo).
  Future<int> scheduleOneOffAlert({
    required String cameraName,
    required DateTime when,
  });
  Future<void> cancelOneOffAlert(int notificationId);

  /// Phase 2: closure/event/weather factors near a camera,
  /// from the backend /live/risk audit block, fetched with the
  /// CAMERA's public coordinates — never the driver's GPS.
  /// Throws on failure; the executor plans without factors and
  /// says so.
  Future<DepartureFactors> departureFactors(Intersection camera);

  /// Phase 2: schedules the departure reminder notification;
  /// returns its id (undo cancels it via [cancelOneOffAlert]).
  Future<int> scheduleDepartureAlert({
    required String destinationName,
    required DateTime when,
  });
  Future<String> digestText();
  void openTicketReport();

  /// Route saving: saved routes on this phone.
  List<SavedRoute> savedRoutes();
  Future<SavedRoute> addSavedRoute(SavedRoute route);
  Future<void> removeSavedRoute(String id);
  Future<void> renameSavedRoute(String id, String name);
  Future<void> restoreSavedRoute(SavedRoute route);

  /// Route saving: geocode a driver-named place. Only the
  /// place text leaves the phone (OpenStreetMap Nominatim,
  /// user-triggered, cached); never GPS or device ID.
  Future<GeocodeResult> geocodePlace(String place);

  /// Route saving: driving route between two public points
  /// (existing OSRM/Google routing). Points are a snapped
  /// public intersection / saved place and the geocoded
  /// destination — raw GPS is never sent.
  Future<RouteResult> routeBetween(LatLngPoint from, LatLngPoint to);

  /// Safer-route suggestions: fastest route plus alternatives
  /// (OSRM alternatives / Google alternatives=true). Same
  /// snapped public points; raw GPS never sent.
  Future<List<RouteResult>> routesBetween(LatLngPoint from, LatLngPoint to);

  /// Settings on the driver's behalf: current whitelisted
  /// values (for undo), and apply one validated setting with
  /// its real side effects (reschedule, wake service, map).
  /// Returns a plain note/warning to speak, or null. Throws
  /// StateError with a plain reason when it cannot apply
  /// (offline pack missing, brain key/model missing).
  Map<String, String> settingsSnapshot();
  Future<String?> applySetting(String setting, String value);
}

/// Live conditions + camera reports, as an optional host
/// capability (separate seam, like OneOffAlertScheduler, so
/// existing BrainHost implementations are untouched). When the
/// host does not provide it, conditions answers say so plainly
/// and reports are not sent — never faked.
abstract class ConditionsHost {
  /// GET /live/conditions scoped to public camera ids. Returns
  /// LiveConditions.unavailable when the backend has no
  /// conditions endpoint yet; throws on network failure.
  Future<LiveConditions> liveConditions({List<String> cameraIds});

  /// Sends one privacy-safe camera report (public camera /
  /// intersection only — never driver GPS).
  Future<CameraReportResult> reportCamera({
    required CameraStatusKind reportType,
    String? cameraId,
    String? intersection,
    double? cameraLatitude,
    double? cameraLongitude,
  });
}

/// Route-watch storage, optional host capability like
/// [ConditionsHost]. Production wiring supplies the real
/// RouteWatchService (plus background-task re-sync).
abstract class RouteWatchHost {
  RouteWatch? routeWatchFor(String routeId);
  Future<void> setRouteWatch(RouteWatch watch);
  Future<void> removeRouteWatch(String routeId);
}

/// A computed route-saving preview: the real route, the
/// camera intersections it crosses in driving order, and the
/// deterministic spoken readback. Computed at propose time so
/// the driver hears exactly what would be saved BEFORE
/// confirming; refusing saves nothing.
class RoutePreview {
  const RoutePreview({
    required this.name,
    required this.originLabel,
    required this.destinationLabel,
    required this.origin,
    required this.destination,
    required this.route,
    required this.cameras,
    this.safer,
    this.saferNote,
  });

  final String name;
  final String originLabel;
  final String destinationLabel;
  final LatLngPoint origin;
  final LatLngPoint destination;
  final RouteResult route;

  /// Cameras crossed, in driving order.
  final List<Intersection> cameras;

  /// Materially safer alternative preview, when one exists.
  /// Offered, never silently swapped: the driver picks
  /// safer or original by voice or tap before anything saves.
  final RoutePreview? safer;

  /// Why no safer route is offered ("no materially safer
  /// route", offline snapshot note), spoken plainly.
  final String? saferNote;

  RouteRiskOption get riskOption => RouteRiskOption(
    route: route,
    cameras: cameras,
    highCount: cameras
        .where((c) => c.typicalWeekdayBand.toUpperCase() == 'HIGH')
        .length,
    totalScore: cameras.fold(0.0, (sum, c) => sum + c.typicalWeekdayScore),
  );

  String spoken() {
    final miles = route.distanceM / 1609.34;
    final minutes = (route.durationS / 60).round();
    final head =
        'Route to $destinationLabel from $originLabel: '
        '${miles.toStringAsFixed(miles < 10 ? 1 : 0)} miles, '
        'about $minutes minutes. ';
    if (cameras.isEmpty) {
      return '${head}It crosses no camera intersections I know of. '
          '${saferNote ?? ''} Say yes to save it as $name, or no to cancel.';
    }
    final listed = cameras
        .take(8)
        .map((c) {
          final band =
              (c.typicalWeekdayBand.isEmpty ? 'unknown' : c.typicalWeekdayBand)
                  .toLowerCase();
          return '${c.intersection}, $band';
        })
        .join('; ');
    final more = cameras.length > 8 ? '; and ${cameras.length - 8} more' : '';
    final high = cameras
        .where((c) => c.typicalWeekdayBand.toUpperCase() == 'HIGH')
        .length;
    final base =
        '$head It crosses ${cameras.length} camera '
        'intersection${cameras.length == 1 ? '' : 's'}'
        '${high == 0 ? '' : ', $high usually high risk'}: '
        '$listed$more. Typical risk shown.';
    if (safer != null) {
      return '$base ${saferRouteComparison(riskOption, safer!.riskOption)} '
          'Say safer to save the safer route as $name, original to '
          'save this one, or no to cancel. Or tap your choice.';
    }
    return '$base ${saferNote ?? ''} '
        'Say yes to save this route as $name, or no to cancel.';
  }

  SavedRoute toSavedRoute(DateTime now) => SavedRoute(
    id: now.millisecondsSinceEpoch.toString(),
    name: name,
    destinationLabel: destinationLabel,
    originLabel: originLabel,
    destinationLat: destination.latitude,
    destinationLng: destination.longitude,
    originLat: origin.latitude,
    originLng: origin.longitude,
    distanceM: route.distanceM,
    durationS: route.durationS,
    source: route.source,
    cameras: [
      for (final c in cameras)
        SavedRouteCamera(
          cameraId: c.cameraId,
          name: c.intersection,
          band: c.typicalWeekdayBand,
          score: c.typicalWeekdayScore,
        ),
    ],
    createdAtIso: now.toIso8601String(),
  );
}

/// Check-route preview: spoken risk answer plus, when a
/// materially safer alternative exists, the safer preview
/// awaiting the driver's safer/original choice.
class RouteCheckPreview {
  const RouteCheckPreview({required this.spoken, this.safer, this.savedRoute});
  final String spoken;
  final RoutePreview? safer;
  final SavedRoute? savedRoute;
}

/// One executed action in the persisted log.
class BrainLogEntry {
  BrainLogEntry({
    required this.id,
    required this.at,
    required this.actionWire,
    required this.description,
    required this.spoken,
    this.undo,
    this.undoUnavailableReason,
    this.undone = false,
    this.blocksUndo = true,
  });

  final String id;
  final DateTime at;
  final String actionWire;

  /// Deterministic description ("save STATE AND 79TH").
  final String description;

  /// What was spoken when it executed.
  final String spoken;

  /// Serializable inverse operation, or null when the action
  /// cannot be undone (see [undoUnavailableReason]).
  final Map<String, dynamic>? undo;
  final String? undoUnavailableReason;
  bool undone;

  /// Executed actions block undo (the latest one is what "undo
  /// that" means). Undo records themselves do not block, so
  /// repeated "undo that" walks back through a plan step by step.
  final bool blocksUndo;

  Map<String, dynamic> toJson() => {
    'id': id,
    'at': at.toIso8601String(),
    'action': actionWire,
    'description': description,
    'spoken': spoken,
    'undo': undo,
    'undo_unavailable_reason': undoUnavailableReason,
    'undone': undone,
    'blocks_undo': blocksUndo,
  };

  factory BrainLogEntry.fromJson(Map<String, dynamic> json) => BrainLogEntry(
    id: (json['id'] ?? '').toString(),
    at:
        DateTime.tryParse((json['at'] ?? '').toString()) ??
        DateTime.fromMillisecondsSinceEpoch(0),
    actionWire: (json['action'] ?? '').toString(),
    description: (json['description'] ?? '').toString(),
    spoken: (json['spoken'] ?? '').toString(),
    undo: (json['undo'] as Map?)?.cast<String, dynamic>(),
    undoUnavailableReason: json['undo_unavailable_reason']?.toString(),
    undone: json['undone'] == true,
    blocksUndo: json['blocks_undo'] != false,
  );
}

/// Persisted action log (SharedPreferences JSON, newest last,
/// capped). Survives restarts so undo works across sessions.
class BrainActionLog {
  BrainActionLog({this.maxEntries = 50});

  static const String prefsKey = 'brain_action_log';
  final int maxEntries;
  List<BrainLogEntry>? _cache;

  Future<List<BrainLogEntry>> entries() async {
    if (_cache != null) return _cache!;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(prefsKey);
    var list = <BrainLogEntry>[];
    if (raw != null) {
      try {
        list = (jsonDecode(raw) as List)
            .map((e) => BrainLogEntry.fromJson(e as Map<String, dynamic>))
            .toList();
      } catch (_) {
        list = [];
      }
    }
    return _cache = list;
  }

  Future<void> append(BrainLogEntry entry) async {
    final list = await entries();
    list.add(entry);
    while (list.length > maxEntries) {
      list.removeAt(0);
    }
    await _persist();
  }

  Future<void> markUndone(String id) async {
    final list = await entries();
    for (final entry in list) {
      if (entry.id == id) entry.undone = true;
    }
    await _persist();
  }

  /// The entry "undo that" refers to: latest executed action not
  /// already undone.
  Future<BrainLogEntry?> lastUndoableCandidate() async {
    final list = await entries();
    for (final entry in list.reversed) {
      if (entry.blocksUndo && !entry.undone) return entry;
    }
    return null;
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      prefsKey,
      jsonEncode((_cache ?? []).map((e) => e.toJson()).toList()),
    );
  }
}

/// Result of executing one validated action.
class BrainExecution {
  const BrainExecution({
    required this.spoken,
    this.undo,
    this.undoUnavailableReason,
  });

  final String spoken;
  final Map<String, dynamic>? undo;
  final String? undoUnavailableReason;
}

class BrainExecutor {
  BrainExecutor({
    required this.host,
    BrainActionLog? log,
    DateTime Function()? now,
  }) : log = log ?? BrainActionLog(),
       _now = now ?? DateTime.now;

  final BrainHost host;
  final BrainActionLog log;
  final DateTime Function() _now;
  int _sequence = 0;

  /// Executes validated actions in order, logging each one.
  /// Stops at the first failure and reports it plainly with how
  /// many steps completed (Cocoonance plan rule). Returns the
  /// spoken lines to say, in order.
  Future<List<String>> executePlan(
    List<BrainAction> actions, {
    Map<int, DeparturePlan> departurePlans = const {},
    Map<int, RoutePreview> routePreviews = const {},
    Map<int, RouteCheckPreview> routeCheckPreviews = const {},
    bool useSaferRoute = false,
  }) async {
    final spoken = <String>[];
    for (var i = 0; i < actions.length; i++) {
      final action = actions[i];
      try {
        final result = await executeOne(
          action,
          departurePlan: departurePlans[i],
          planAlreadySpoken:
              departurePlans.containsKey(i) ||
              routePreviews.containsKey(i) ||
              routeCheckPreviews.containsKey(i),
          routePreview: routePreviews[i],
          routeCheckPreview: routeCheckPreviews[i],
          useSaferRoute: useSaferRoute,
        );
        await log.append(
          BrainLogEntry(
            id: '${_now().millisecondsSinceEpoch}-${_sequence++}',
            at: _now(),
            actionWire: action.spec.wire,
            description: action.describe(),
            spoken: result.spoken,
            undo: result.undo,
            undoUnavailableReason: result.undoUnavailableReason,
          ),
        );
        spoken.add(result.spoken);
      } catch (_) {
        spoken.add(
          'I could not ${action.describe()}. '
          '${i == 0 ? 'Nothing was done.' : '$i of ${actions.length} steps completed; the rest were not done. Say undo that to take back the last step.'}',
        );
        break;
      }
    }
    return spoken;
  }

  /// Executes one validated action. Throws on failure; the
  /// caller reports it. Read-only actions carry an honest
  /// "nothing to undo" reason.
  Future<BrainExecution> executeOne(
    BrainAction action, {
    DeparturePlan? departurePlan,
    bool planAlreadySpoken = false,
    RoutePreview? routePreview,
    RouteCheckPreview? routeCheckPreview,
    bool useSaferRoute = false,
  }) async {
    switch (action.kind) {
      case BrainActionKind.setDigestTime:
        final prior = host.digestTime();
        final hour = action.hour ?? prior.hour;
        final minute = action.minute ?? 0;
        await host.setDigestTime(hour, minute);
        return BrainExecution(
          spoken:
              'Digest time set to ${spokenTime(hour, minute)}. '
              'Say undo that to put it back.',
          undo: {
            'op': 'set_digest_time',
            'hour': prior.hour,
            'minute': prior.minute,
          },
        );
      case BrainActionKind.saveCamera:
        final camera = await _cameraById(action.cameraId);
        if (host.saved().any((s) => s.cameraId == camera.cameraId)) {
          return BrainExecution(
            spoken: '${camera.intersection} is already in your saved cameras.',
            undoUnavailableReason: 'it was already saved, so nothing changed',
          );
        }
        await host.saveCamera(camera);
        return BrainExecution(
          spoken: 'Saved ${camera.intersection}. Say undo that to remove it.',
          undo: {'op': 'remove_saved_camera', 'camera_id': camera.cameraId},
        );
      case BrainActionKind.removeSavedCamera:
        final existing = host
            .saved()
            .where((s) => s.cameraId == action.cameraId)
            .toList();
        if (existing.isEmpty) {
          return BrainExecution(
            spoken: '${action.cameraName} is not in your saved cameras.',
            undoUnavailableReason: 'nothing was removed',
          );
        }
        final entry = existing.first;
        await host.removeSavedCamera(entry.cameraId);
        return BrainExecution(
          spoken:
              'Removed ${entry.intersection} from your saved cameras. '
              'Say undo that to save it again.',
          undo: {
            'op': 'save_camera',
            'camera_id': entry.cameraId,
            'intersection': entry.intersection,
            'latitude': entry.latitude,
            'longitude': entry.longitude,
          },
        );
      case BrainActionKind.setAlert:
        final when = _alertTime(action);
        final id = await host.scheduleOneOffAlert(
          cameraName: action.cameraName ?? 'that camera',
          when: when,
        );
        return BrainExecution(
          spoken:
              'Alert set for ${action.cameraName} at '
              '${spokenTime(when.hour, when.minute)}'
              '${_dayLabel(when)}. Say undo that to cancel it.',
          undo: {'op': 'cancel_alert', 'notification_id': id},
        );
      case BrainActionKind.watchArea:
        final camera = await _cameraById(action.cameraId);
        if (camera.latitude == null || camera.longitude == null) {
          throw StateError('camera has no coordinates');
        }
        final radius = (action.radiusM ?? 1000).toDouble();
        final duplicate = host.watchAreas().any(
          (a) =>
              a.name == camera.intersection &&
              (a.latitude - camera.latitude!).abs() < 0.0001 &&
              (a.longitude - camera.longitude!).abs() < 0.0001,
        );
        if (duplicate) {
          return BrainExecution(
            spoken:
                'You are already watching the area around '
                '${camera.intersection}.',
            undoUnavailableReason: 'it was already being watched',
          );
        }
        final area = await host.addWatchArea(
          name: camera.intersection,
          latitude: camera.latitude!,
          longitude: camera.longitude!,
          radiusM: radius,
        );
        return BrainExecution(
          spoken:
              'Watching the area around ${camera.intersection}. '
              'Say undo that to stop.',
          undo: {'op': 'remove_watch_area', 'area_id': area.id},
        );
      case BrainActionKind.stopWatch:
        final areas = host
            .watchAreas()
            .where((a) => a.name == action.areaName)
            .toList();
        if (areas.isEmpty) {
          return BrainExecution(
            spoken: 'There is no watch area called ${action.areaName}.',
            undoUnavailableReason: 'nothing was changed',
          );
        }
        final area = areas.first;
        await host.removeWatchArea(area.id);
        return BrainExecution(
          spoken:
              'Stopped watching ${area.name}. Say undo that to watch it again.',
          undo: {
            'op': 'add_watch_area',
            'name': area.name,
            'latitude': area.latitude,
            'longitude': area.longitude,
            'radius_m': area.radiusM,
          },
        );
      case BrainActionKind.reportTicket:
        host.openTicketReport();
        return const BrainExecution(
          spoken:
              'Opening the ticket report. Pick the camera and time '
              'when you are stopped.',
          undoUnavailableReason:
              'opening a screen cannot be undone; just go back',
        );
      case BrainActionKind.explainRisk:
        return BrainExecution(
          spoken: await _explainRisk(action),
          undoUnavailableReason: 'that was a read-only answer',
        );
      case BrainActionKind.safestDeparture:
        return BrainExecution(
          spoken: await _safestDeparture(action),
          undoUnavailableReason: 'that was a read-only answer',
        );
      case BrainActionKind.readDigest:
        return BrainExecution(
          spoken: await host.digestText(),
          undoUnavailableReason: 'that was a read-only answer',
        );
      case BrainActionKind.nearestCamera:
        return BrainExecution(
          spoken: await _nearestCamera(),
          undoUnavailableReason: 'that was a read-only answer',
        );
      case BrainActionKind.riskAt:
        return BrainExecution(
          spoken: await _riskAt(action),
          undoUnavailableReason: 'that was a read-only answer',
        );
      case BrainActionKind.planDeparture:
      case BrainActionKind.setDepartureAlert:
        // Confirmed execution: set the departure alert at the
        // deterministically computed departure time. The plan
        // itself was already spoken in the readback preview
        // (brain_service.dart) when one was computed there;
        // without a preview, speak it now before the alert
        // line. Undo cancels the alert.
        final plan = departurePlan ?? await computeDeparturePlanFor(action);
        final now = _now();
        final alertAt =
            plan.departAt.isAfter(now.add(const Duration(minutes: 1)))
            ? plan.departAt
            : now.add(const Duration(minutes: 1));
        final id = await host.scheduleDepartureAlert(
          destinationName: plan.destinationName,
          when: alertAt,
        );
        final alertLine = plan.leaveNow
            ? 'Departure alert set for ${plan.destinationName}: '
                  'leave now. Say undo that to cancel it.'
            : 'Departure alert set for ${plan.destinationName}. '
                  'I will remind you at '
                  '${spokenTime(alertAt.hour, alertAt.minute)}'
                  '${_dayLabel(alertAt)}. Say undo that to cancel it.';
        return BrainExecution(
          spoken: planAlreadySpoken
              ? alertLine
              : '${plan.spoken(now)} $alertLine',
          undo: {'op': 'cancel_alert', 'notification_id': id},
        );
      case BrainActionKind.saveRoute:
        var preview = routePreview ?? await computeRoutePreviewFor(action);
        if (useSaferRoute && preview.safer != null) {
          preview = preview.safer!;
        }
        final saved = await host.addSavedRoute(preview.toSavedRoute(_now()));
        return BrainExecution(
          spoken:
              '${planAlreadySpoken ? '' : '${preview.spoken()} '}'
              'Saved route ${saved.name} with '
              '${saved.cameras.length} camera intersection'
              '${saved.cameras.length == 1 ? '' : 's'}. '
              'Ask how your ${saved.name} route is any time, '
              'even offline. Say undo that to remove it.',
          undo: {'op': 'remove_saved_route', 'route_id': saved.id},
        );
      case BrainActionKind.checkRoute:
        final check = routeCheckPreview ?? await computeRouteCheckFor(action);
        if (useSaferRoute && check.safer != null && check.savedRoute != null) {
          final old = check.savedRoute!;
          final saved = await host.addSavedRoute(
            check.safer!.toSavedRoute(_now()),
          );
          await host.removeSavedRoute(old.id);
          // The departure watch follows the route it was set on.
          await _transferRouteWatch(old.id, saved.id);
          return BrainExecution(
            spoken:
                'Saved the safer route as ${saved.name} with '
                '${saved.cameras.length} camera intersection'
                '${saved.cameras.length == 1 ? '' : 's'}, replacing '
                'your original. Say undo that to bring the original back.',
            undo: {
              'op': 'replace_saved_route',
              'remove_id': saved.id,
              'route': old.toJson(),
            },
          );
        }
        return BrainExecution(
          spoken: check.safer != null
              ? '${check.spoken} Keeping your original route.'
              : check.spoken,
          undoUnavailableReason: 'that was a read-only answer',
        );
      case BrainActionKind.renameRoute:
        final route = _savedRouteByName(action.routeName);
        if (route == null) {
          return BrainExecution(
            spoken: 'There is no saved route called ${action.routeName}.',
            undoUnavailableReason: 'nothing was changed',
          );
        }
        final newName = action.newRouteName ?? route.name;
        if (newName == route.name) {
          return BrainExecution(
            spoken: 'Your route is already called ${route.name}.',
            undoUnavailableReason: 'nothing was changed',
          );
        }
        await host.renameSavedRoute(route.id, newName);
        return BrainExecution(
          spoken:
              'Renamed your ${route.name} route to $newName. '
              'Say undo that to put the old name back.',
          undo: {
            'op': 'rename_saved_route',
            'route_id': route.id,
            'name': route.name,
          },
        );
      case BrainActionKind.setSetting:
        final setting = action.setting!;
        final value = action.settingValue!;
        final before = host.settingsSnapshot();
        final note = await host.applySetting(setting, value);
        final after = host.settingsSnapshot();
        // Undo restores every whitelisted key this change
        // touched (preset also moves base URL/model).
        final restore = <String, String>{
          for (final e in before.entries)
            if (after[e.key] != e.value) e.key: e.value,
        };
        if (restore.isEmpty) {
          return BrainExecution(
            spoken:
                '${brainSettingLabel(setting)} is already $value.'
                '${note == null ? '' : ' $note'}',
            undoUnavailableReason: 'nothing was changed',
          );
        }
        return BrainExecution(
          spoken:
              'Set ${brainSettingLabel(setting)} to $value.'
              '${note == null ? '' : ' $note'} '
              'Say undo that to put it back.',
          undo: {'op': 'restore_settings', 'values': restore},
        );
      case BrainActionKind.removeRoute:
        final route = _savedRouteByName(action.routeName);
        if (route == null) {
          return BrainExecution(
            spoken: 'There is no saved route called ${action.routeName}.',
            undoUnavailableReason: 'nothing was changed',
          );
        }
        await host.removeSavedRoute(route.id);
        return BrainExecution(
          spoken:
              'Removed your ${route.name} route. '
              'Say undo that to bring it back.',
          undo: {'op': 'restore_saved_route', 'route': route.toJson()},
        );
      case BrainActionKind.checkConditions:
        return BrainExecution(
          spoken: await _checkConditions(action),
          undoUnavailableReason: 'that was a read-only answer',
        );
      case BrainActionKind.cameraStatus:
        return BrainExecution(
          spoken: await _cameraStatus(action),
          undoUnavailableReason: 'that was a read-only answer',
        );
      case BrainActionKind.reportCamera:
        return _reportCamera(action);
      case BrainActionKind.watchRoute:
        return _watchRoute(action);
      case BrainActionKind.stopRouteWatch:
        return _stopRouteWatch(action);
    }
  }

  /// Camera ids a conditions/status ask is scoped to: the named
  /// route's cameras, the named camera, or the saved cameras.
  List<String> _conditionsScopeIds(BrainAction action) {
    final route = _savedRouteByName(action.routeName);
    if (route != null) return route.cameras.map((c) => c.cameraId).toList();
    if (action.cameraId != null) return [action.cameraId!];
    return host.saved().map((s) => s.cameraId).toList();
  }

  Future<String> _checkConditions(BrainAction action) async {
    final conditionsHost = host;
    if (conditionsHost is! ConditionsHost) {
      return 'Live conditions are not wired up in this build yet, '
          'so I can only give you camera risk right now.';
    }
    final focus = action.conditionsFocus ?? 'conditions';
    try {
      final conditions = await (conditionsHost as ConditionsHost)
          .liveConditions(cameraIds: _conditionsScopeIds(action));
      final summary = conditions.spokenSummary(focus: focus);
      final route = _savedRouteByName(action.routeName);
      if (route != null && conditions.available) {
        return 'On your ${route.name} route: '
            '${summary[0].toLowerCase()}${summary.substring(1)}';
      }
      return summary;
    } catch (_) {
      return 'I could not load live conditions just now. '
          'Camera risk still works — ask how your route is.';
    }
  }

  Future<String> _cameraStatus(BrainAction action) async {
    final conditionsHost = host;
    if (conditionsHost is! ConditionsHost) {
      return 'Camera status is not wired up in this build yet.';
    }
    try {
      final conditions = await (conditionsHost as ConditionsHost)
          .liveConditions(cameraIds: _conditionsScopeIds(action));
      if (!conditions.available) {
        return 'Camera status reports are not available from the '
            'backend yet, so assume cameras are active and drive '
            'carefully.';
      }
      if (action.cameraId != null) {
        final status = conditions.statusFor(action.cameraId!);
        final name = action.cameraName ?? 'That camera';
        if (status == null || status.kind == CameraStatusKind.active) {
          return '$name is reported active. No flashing, out of '
              'service, or removed report right now.';
        }
        return '$name is reported ${status.kind.label}.';
      }
      return conditions.spokenSummary(focus: 'camera_status');
    } catch (_) {
      return 'I could not load camera status just now.';
    }
  }

  Future<BrainExecution> _reportCamera(BrainAction action) async {
    final conditionsHost = host;
    if (conditionsHost is! ConditionsHost) {
      return const BrainExecution(
        spoken:
            'Camera reports are not wired up in this build yet, '
            'so nothing was sent.',
        undoUnavailableReason: 'nothing was sent',
      );
    }
    final type = cameraStatusKindFromWire(action.reportType);
    String? cameraId = action.cameraId;
    String? intersection = action.reportPlace ?? action.cameraName;
    double? latitude;
    double? longitude;
    if (action.cameraId != null) {
      try {
        final camera = await _cameraById(action.cameraId);
        intersection = camera.intersection;
        latitude = camera.latitude;
        longitude = camera.longitude;
      } catch (_) {
        // Report by id/name anyway; coords are optional.
      }
    } else if (action.reportPlace != null) {
      // New camera: geocode the named intersection to its public
      // point so the report can be placed. Only the intersection
      // text leaves the phone for this, never driver GPS.
      try {
        final place = await host.geocodePlace(action.reportPlace!);
        latitude = place.lat;
        longitude = place.lng;
      } catch (_) {
        // Text-only report; the structured endpoint may still
        // accept it, and failure is reported honestly below.
      }
    }
    try {
      await (conditionsHost as ConditionsHost).reportCamera(
        reportType: type,
        cameraId: cameraId,
        intersection: intersection,
        cameraLatitude: latitude,
        cameraLongitude: longitude,
      );
    } catch (_) {
      return BrainExecution(
        spoken:
            'I could not send that camera report just now. '
            'Nothing was sent — try again when you are stopped.',
        undoUnavailableReason: 'nothing was sent',
      );
    }
    final what = switch (type) {
      CameraStatusKind.flashing => 'flashing',
      CameraStatusKind.outOfService => 'out of service',
      CameraStatusKind.removed => 'removed',
      CameraStatusKind.newlyReported => 'a new camera',
      _ => type.label,
    };
    return BrainExecution(
      spoken:
          'Reported ${intersection ?? 'that camera'} as $what. '
          'Thank you — I sent only the intersection, not your '
          'location.',
      undoUnavailableReason: 'a sent report cannot be unsent',
    );
  }

  Future<BrainExecution> _watchRoute(BrainAction action) async {
    final route = _savedRouteByName(action.routeName);
    if (route == null) {
      return BrainExecution(
        spoken: 'There is no saved route called ${action.routeName}.',
        undoUnavailableReason: 'nothing was changed',
      );
    }
    final watchHost = host;
    if (watchHost is! RouteWatchHost) {
      return const BrainExecution(
        spoken:
            'Route watch is not wired up in this build yet, '
            'so nothing was set.',
        undoUnavailableReason: 'nothing was changed',
      );
    }
    final prior = (watchHost as RouteWatchHost).routeWatchFor(route.id);
    final watch = RouteWatch(
      routeId: route.id,
      departureHour: action.hour ?? prior?.departureHour ?? 7,
      departureMinute: action.minute ?? prior?.departureMinute ?? 0,
      weekdays: action.weekdays.isNotEmpty
          ? action.weekdays.toSet()
          : (prior?.weekdays ?? const {1, 2, 3, 4, 5}),
      leadMinutes: action.leadMinutes ?? prior?.leadMinutes ?? 30,
    );
    await (watchHost as RouteWatchHost).setRouteWatch(watch);
    return BrainExecution(
      spoken:
          'Watching your ${route.name} route. You leave '
          '${spokenTime(watch.departureHour, watch.departureMinute)} '
          'on ${RouteWatch.weekdaysLabel(watch.weekdays)}; I will '
          'recheck ${watch.leadMinutes} minutes before and alert '
          'you only if risk spikes, high-risk cameras increase, or '
          'conditions turn — with a safer route offer. '
          'Say undo that to stop watching.',
      undo: {
        'op': 'restore_route_watch',
        'route_id': route.id,
        'watch': prior?.toJson(),
      },
    );
  }

  Future<BrainExecution> _stopRouteWatch(BrainAction action) async {
    final route = _savedRouteByName(action.routeName);
    if (route == null) {
      return BrainExecution(
        spoken: 'There is no saved route called ${action.routeName}.',
        undoUnavailableReason: 'nothing was changed',
      );
    }
    final watchHost = host;
    if (watchHost is! RouteWatchHost) {
      return const BrainExecution(
        spoken: 'Route watch is not wired up in this build yet.',
        undoUnavailableReason: 'nothing was changed',
      );
    }
    final prior = (watchHost as RouteWatchHost).routeWatchFor(route.id);
    if (prior == null || !prior.enabled) {
      return BrainExecution(
        spoken: 'Your ${route.name} route is not being watched.',
        undoUnavailableReason: 'nothing was changed',
      );
    }
    await (watchHost as RouteWatchHost).removeRouteWatch(route.id);
    return BrainExecution(
      spoken:
          'Stopped watching your ${route.name} route. '
          'Say undo that to watch it again.',
      undo: {
        'op': 'restore_route_watch',
        'route_id': route.id,
        'watch': prior.toJson(),
      },
    );
  }

  SavedRoute? _savedRouteByName(String? name) {
    if (name == null) return null;
    for (final route in host.savedRoutes()) {
      if (route.name == name) return route;
    }
    return null;
  }

  /// Moves a route watch across a safer-route swap (or its undo).
  /// No-op without a RouteWatchHost or a watch to move.
  Future<void> _transferRouteWatch(String fromId, String toId) async {
    final watchHost = host;
    if (watchHost is! RouteWatchHost) return;
    final watch = (watchHost as RouteWatchHost).routeWatchFor(fromId);
    if (watch == null) return;
    await (watchHost as RouteWatchHost).removeRouteWatch(fromId);
    await (watchHost as RouteWatchHost).setRouteWatch(
      RouteWatch(
        routeId: toId,
        enabled: watch.enabled,
        departureHour: watch.departureHour,
        departureMinute: watch.departureMinute,
        weekdays: watch.weekdays,
        leadMinutes: watch.leadMinutes,
      ),
    );
  }

  /// Route preview: resolve origin/destination to public
  /// points, fetch the driving route, match crossed cameras.
  /// Origin: driver-named place, else the nearest public
  /// camera intersection to the driver (computed on-phone;
  /// raw GPS never leaves). Destination: saved area/camera
  /// match first (no network), else geocoded place text.
  Future<RoutePreview> computeRoutePreviewFor(BrainAction action) async {
    final cameras = await host.cameras();
    final destination = await _resolvePlace(
      action.destinationPlace ?? '',
      cameras,
    );
    final ({String label, LatLngPoint point}) origin;
    if (action.originPlace != null) {
      origin = await _resolvePlace(action.originPlace!, cameras);
    } else {
      final position = await host.position();
      if (position == null) {
        throw StateError(
          'I need your location, or a starting place, to plan that route',
        );
      }
      Intersection? nearest;
      var bestM = double.infinity;
      for (final camera in cameras) {
        if (camera.latitude == null || camera.longitude == null) continue;
        final d = RouteService.distanceM(
          LatLngPoint(position.latitude, position.longitude),
          LatLngPoint(camera.latitude!, camera.longitude!),
        );
        if (d < bestM) {
          bestM = d;
          nearest = camera;
        }
      }
      if (nearest == null) {
        throw StateError('I could not load the camera list');
      }
      origin = (
        label: 'near ${nearest.intersection}',
        point: LatLngPoint(nearest.latitude!, nearest.longitude!),
      );
    }
    final routes = await host.routesBetween(origin.point, destination.point);
    final route = routes.first;
    final name = action.routeName ?? _defaultRouteName(destination.label);
    RoutePreview previewFor(
      RouteResult r, {
      RoutePreview? safer,
      String? note,
    }) => RoutePreview(
      name: name,
      originLabel: origin.label,
      destinationLabel: destination.label,
      origin: origin.point,
      destination: destination.point,
      route: r,
      cameras: camerasAlongRoute(r, cameras).map((e) => e.camera).toList(),
      safer: safer,
      saferNote: note,
    );
    final original = previewFor(route);
    final saferOption = recommendSaferRoute(original.riskOption, [
      for (final alt in routes.skip(1)) scoreRouteOption(alt, cameras),
    ]);
    if (saferOption == null) {
      return previewFor(
        route,
        note: routes.length > 1
            ? 'I checked ${routes.length - 1} alternative'
                  '${routes.length == 2 ? '' : 's'}; none is materially safer.'
            : 'No alternative route was offered to compare.',
      );
    }
    return previewFor(route, safer: previewFor(saferOption.route));
  }

  String _defaultRouteName(String destinationLabel) {
    // Short spoken name: first segment of the geocoded label
    // ("Chicago Heights, Cook County, Illinois" -> "Chicago
    // Heights"), uniquified against existing routes.
    var base = destinationLabel.split(',').first.trim();
    if (base.isEmpty) base = 'Saved route';
    if (base.length > 48) base = base.substring(0, 48).trim();
    final taken = host.savedRoutes().map((r) => r.name.toLowerCase()).toSet();
    if (!taken.contains(base.toLowerCase())) return base;
    for (var i = 2; i < 100; i++) {
      final candidate = '$base $i';
      if (!taken.contains(candidate.toLowerCase())) return candidate;
    }
    return base;
  }

  /// Saved area / real camera first (offline, exact), else
  /// geocode the driver's place text.
  Future<({String label, LatLngPoint point})> _resolvePlace(
    String place,
    List<Intersection> cameras,
  ) async {
    final wanted = place.trim().toLowerCase();
    for (final area in host.watchAreas()) {
      if (area.name.toLowerCase() == wanted) {
        return (
          label: area.name,
          point: LatLngPoint(area.latitude, area.longitude),
        );
      }
    }
    for (final camera in cameras) {
      if (camera.intersection.toLowerCase() == wanted &&
          camera.latitude != null &&
          camera.longitude != null) {
        return (
          label: camera.intersection,
          point: LatLngPoint(camera.latitude!, camera.longitude!),
        );
      }
    }
    final result = await host.geocodePlace(place);
    return (label: result.label, point: LatLngPoint(result.lat, result.lng));
  }

  /// Check preview: spoken risk + materially safer
  /// alternative (fetched live; offline keeps the snapshot
  /// answer and says safer routes cannot be checked offline).
  Future<RouteCheckPreview> computeRouteCheckFor(BrainAction action) async {
    final route = _savedRouteByName(action.routeName);
    if (route == null) {
      return RouteCheckPreview(
        spoken: 'There is no saved route called ${action.routeName}.',
      );
    }
    final spoken = await _checkRoute(action);
    try {
      final cameras = await host.cameras();
      final routes = await host.routesBetween(
        LatLngPoint(route.originLat, route.originLng),
        LatLngPoint(route.destinationLat, route.destinationLng),
      );
      // Original = the saved snapshot itself, so a previously
      // saved safer route is not "improved" back to fastest.
      final original = RouteRiskOption(
        route: RouteResult(
          points: const [],
          distanceM: route.distanceM,
          durationS: route.durationS,
          source: route.source,
        ),
        cameras: [
          for (final c in route.cameras)
            cameras.firstWhere(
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
        totalScore: route.cameras.fold(0.0, (sum, c) => sum + c.score),
      );
      final saferOption = recommendSaferRoute(original, [
        for (final alt in routes) scoreRouteOption(alt, cameras),
      ]);
      if (saferOption == null) {
        return RouteCheckPreview(
          spoken:
              '$spoken I checked alternative routes; '
              'none is materially safer.',
          savedRoute: route,
        );
      }
      final safer = RoutePreview(
        name: route.name,
        originLabel: route.originLabel,
        destinationLabel: route.destinationLabel,
        origin: LatLngPoint(route.originLat, route.originLng),
        destination: LatLngPoint(route.destinationLat, route.destinationLng),
        route: saferOption.route,
        cameras: saferOption.cameras,
      );
      return RouteCheckPreview(
        spoken:
            '$spoken ${saferRouteComparison(original, saferOption)} '
            'Say safer to save the safer route instead, original to '
            'keep this one, or no to cancel. Or tap your choice.',
        safer: safer,
        savedRoute: route,
      );
    } catch (_) {
      return RouteCheckPreview(
        spoken:
            '$spoken Offline snapshot shown; safer routes '
            'cannot be checked until you are back online.',
        savedRoute: route,
      );
    }
  }

  /// Saved-route risk from the stored intersections. Today's
  /// predictions when reachable; the stored typical snapshot
  /// offline — labelled either way, never silently stale.
  Future<String> _checkRoute(BrainAction action) async {
    final route = _savedRouteByName(action.routeName);
    if (route == null) {
      return 'There is no saved route called ${action.routeName}.';
    }
    if (route.cameras.isEmpty) {
      return 'Your ${route.name} route to ${route.destinationLabel} '
          'crosses no camera intersections I know of.';
    }
    final predictions = <String, Prediction>{};
    for (final camera in route.cameras) {
      try {
        predictions[camera.cameraId] = await host.predict(camera.cameraId);
      } catch (_) {
        break;
      }
    }
    if (predictions.length == route.cameras.length) {
      final high =
          predictions.values.where((p) => p.riskLevel == 'HIGH').toList()
            ..sort((a, b) => b.dailyPrediction.compareTo(a.dailyPrediction));
      final worst = predictions.values.reduce(
        (a, b) => a.dailyPrediction >= b.dailyPrediction ? a : b,
      );
      final base =
          'Your ${route.name} route crosses '
          '${route.cameras.length} camera intersections. '
          'Today ${high.length} '
          '${high.length == 1 ? 'is' : 'are'} high risk. '
          'Worst is ${worst.intersection ?? worst.cameraId}, '
          '${worst.riskLevel.toLowerCase()}, about '
          '${worst.dailyPrediction.round()} tickets expected today.';
      return '$base${await _routeConditionsSuffix(route)}';
    }
    final high = route.cameras
        .where((c) => c.band.toUpperCase() == 'HIGH')
        .length;
    final worst = route.cameras.reduce((a, b) => a.score >= b.score ? a : b);
    return 'Your ${route.name} route crosses '
        '${route.cameras.length} camera intersections: '
        '${route.cameras.map((c) => c.name).join('; ')}. '
        'Offline, so this is typical risk: $high usually high, '
        'worst ${worst.name}, '
        '${worst.band.isEmpty ? 'unknown' : worst.band.toLowerCase()}.';
  }

  /// Camera-status / conditions warnings merged into a route
  /// check: only what needs attention (flashing/out/removed/new
  /// on the route, active school zones, severe weather, heavy
  /// traffic). Empty when conditions are unavailable or clear —
  /// the risk answer stands on its own either way.
  Future<String> _routeConditionsSuffix(SavedRoute route) async {
    final conditionsHost = host;
    if (conditionsHost is! ConditionsHost) return '';
    try {
      final conditions = await (conditionsHost as ConditionsHost)
          .liveConditions(
            cameraIds: route.cameras.map((c) => c.cameraId).toList(),
          );
      if (!conditions.available) return '';
      final parts = <String>[];
      for (final status in conditions.attentionFor(
        route.cameras.map((c) => c.cameraId),
      )) {
        final name = status.intersection.isEmpty
            ? route.cameras
                  .firstWhere(
                    (c) => c.cameraId == status.cameraId,
                    orElse: () => const SavedRouteCamera(
                      cameraId: '',
                      name: 'A camera on your route',
                      band: '',
                      score: 0,
                    ),
                  )
                  .name
            : status.intersection;
        parts.add('$name is reported ${status.kind.label}');
      }
      if (conditions.schoolZone.active == true) {
        parts.add('school zones are active');
      }
      if (conditions.weather.isSevere) {
        final line = conditions.weather.spokenLine;
        if (line != null) parts.add(line);
      }
      if (conditions.traffic.isHeavy) {
        final line = conditions.traffic.spokenLine;
        if (line != null) parts.add(line);
      }
      if (parts.isEmpty) return '';
      return ' Conditions: ${parts.join('; ')}.';
    } catch (_) {
      return '';
    }
  }

  /// Phase 2 preview: computes the departure plan for a
  /// validated departure action from real app data, WITHOUT
  /// setting anything. brain_service.dart speaks this in the
  /// readback; the alert is only set after spoken confirmation
  /// (or not at all, on refusal — the plan was still heard).
  Future<DeparturePlan> computeDeparturePlanFor(BrainAction action) async {
    final now = _now();
    final cameras = await host.cameras();
    Intersection byId(String id) => cameras.firstWhere(
      (c) => c.cameraId == id,
      orElse: () => throw StateError('camera $id no longer exists'),
    );

    // Destination cameras: the named camera, or the cameras
    // around the saved area (within its radius, hottest
    // typical first, at most 3; nearest one if the area has
    // none inside it).
    final destinationCameras = <Intersection>[];
    double? destinationLat;
    double? destinationLng;
    if (action.destinationCameraId != null) {
      final camera = byId(action.destinationCameraId!);
      destinationCameras.add(camera);
      destinationLat = camera.latitude;
      destinationLng = camera.longitude;
    } else {
      final areas = host
          .watchAreas()
          .where((a) => a.name == action.destinationAreaName)
          .toList();
      if (areas.isEmpty) {
        throw StateError('saved area no longer exists');
      }
      final area = areas.first;
      destinationLat = area.latitude;
      destinationLng = area.longitude;
      final centre = LatLngPoint(area.latitude, area.longitude);
      final withDistance = <({Intersection camera, double distanceM})>[
        for (final camera in cameras)
          if (camera.latitude != null && camera.longitude != null)
            (
              camera: camera,
              distanceM: RouteService.distanceM(
                centre,
                LatLngPoint(camera.latitude!, camera.longitude!),
              ),
            ),
      ]..sort((a, b) => a.distanceM.compareTo(b.distanceM));
      final inside =
          withDistance.where((e) => e.distanceM <= area.radiusM).toList()..sort(
            (a, b) => _typicalPred(b.camera).compareTo(_typicalPred(a.camera)),
          );
      if (inside.isNotEmpty) {
        destinationCameras.addAll(inside.take(3).map((e) => e.camera));
      } else if (withDistance.isNotEmpty) {
        destinationCameras.add(withDistance.first.camera);
      }
    }
    if (destinationCameras.isEmpty) {
      throw StateError('no cameras for that destination');
    }

    final ordered = <Intersection>[
      for (final stop in action.stops) byId(stop.cameraId),
      ...destinationCameras,
    ];
    final planCameras = <PlanCamera>[];
    for (final camera in ordered) {
      planCameras.add(await _planCamera(camera));
    }

    // Drive time: driver's stated figure wins; else a rough
    // on-device distance estimate (position never leaves the
    // phone); else a stated assumption. +10 minutes per stop.
    final int driveMinutes;
    final DriveTimeSource driveSource;
    if (action.driveMinutes != null) {
      driveMinutes = action.driveMinutes!;
      driveSource = DriveTimeSource.driverStated;
    } else {
      final position = await host.position();
      if (position != null &&
          destinationLat != null &&
          destinationLng != null) {
        final straightM = RouteService.distanceM(
          LatLngPoint(position.latitude, position.longitude),
          LatLngPoint(destinationLat, destinationLng),
        );
        // Road factor 1.3, 30 km/h city average, rounded to
        // the nearest 5 minutes, clamped to a sane drive.
        final minutes =
            (straightM * 1.3 / 1000 / 30 * 60) + action.stops.length * 10;
        driveMinutes = ((minutes / 5).round() * 5).clamp(10, 180);
        driveSource = DriveTimeSource.distanceEstimate;
      } else {
        driveMinutes = 30 + action.stops.length * 10;
        driveSource = DriveTimeSource.assumed;
      }
    }

    return computeDeparturePlan(
      now: now,
      destinationName: action.destinationName ?? 'that place',
      stopNames: [for (final stop in action.stops) stop.cameraName],
      camerasInOrder: planCameras,
      arriveBy: _arriveBy(action, now),
      driveMinutes: driveMinutes,
      driveSource: driveSource,
    );
  }

  double _typicalPred(Intersection camera) =>
      _isWeekend ? camera.typicalWeekendPred : camera.typicalWeekdayPred;

  Future<PlanCamera> _planCamera(Intersection camera) async {
    var hourly = const <double>[];
    var flat = false;
    if (camera.isSpeed) {
      // Speed cameras have observed typicals, no hourly curve.
      flat = true;
    } else {
      try {
        final prediction = await host.predict(camera.cameraId);
        hourly = [
          for (var h = 0; h < 24; h++)
            prediction.hourEntry(h)?.predictedViolations ?? 0,
        ];
        if (prediction.hourly.isEmpty) flat = true;
      } catch (_) {
        flat = true;
      }
    }
    if (flat) {
      final perHour = _typicalPred(camera) / 24;
      hourly = List<double>.filled(24, perHour);
    }
    DepartureFactors factors;
    try {
      factors = await host.departureFactors(camera);
    } catch (_) {
      factors = const DepartureFactors(available: false);
    }
    return PlanCamera(
      cameraId: camera.cameraId,
      name: camera.intersection,
      hourly: hourly,
      factors: factors,
      hourlyIsFlatTypical: flat,
    );
  }

  /// Arrive-by resolution, mirroring the validator: explicit
  /// today/tomorrow as given; no day + time already passed
  /// today means tomorrow (labelled in the spoken plan).
  DateTime? _arriveBy(BrainAction action, DateTime now) {
    final hour = action.arriveByHour;
    if (hour == null) return null;
    var when = DateTime(
      now.year,
      now.month,
      now.day,
      hour,
      action.arriveByMinute ?? 0,
    );
    if (action.day == 'tomorrow') {
      when = when.add(const Duration(days: 1));
    } else if (action.day == null && !when.isAfter(now)) {
      when = when.add(const Duration(days: 1));
    }
    return when;
  }

  /// "Undo that": restores the prior state of the latest
  /// executed action. Honest when there is nothing to undo or
  /// the last action cannot be undone — it never silently undoes
  /// an older action instead.
  Future<String> undoLast() async {
    final entry = await log.lastUndoableCandidate();
    if (entry == null) return 'Nothing to undo.';
    final undo = entry.undo;
    if (undo == null) {
      return 'The last action, ${entry.description}, cannot be undone: '
          '${entry.undoUnavailableReason ?? 'it cannot be reversed'}.';
    }
    try {
      final spoken = await _applyUndo(undo);
      await log.markUndone(entry.id);
      await log.append(
        BrainLogEntry(
          id: '${_now().millisecondsSinceEpoch}-${_sequence++}',
          at: _now(),
          actionWire: 'undo',
          description: 'undo: ${entry.description}',
          spoken: spoken,
          undoUnavailableReason: 'an undo is not itself undoable',
          blocksUndo: false,
        ),
      );
      final more = await log.lastUndoableCandidate();
      return more == null
          ? spoken
          : '$spoken Say undo that again to also undo: ${more.description}.';
    } catch (_) {
      return 'I could not undo that. Nothing was changed.';
    }
  }

  Future<String> _applyUndo(Map<String, dynamic> undo) async {
    switch (undo['op']) {
      case 'set_digest_time':
        final hour = (undo['hour'] as num).toInt();
        final minute = (undo['minute'] as num).toInt();
        await host.setDigestTime(hour, minute);
        return 'Undone. Digest time is back to ${spokenTime(hour, minute)}.';
      case 'remove_saved_camera':
        await host.removeSavedCamera(undo['camera_id'].toString());
        return 'Undone. Removed it from your saved cameras.';
      case 'save_camera':
        final cameraId = undo['camera_id'].toString();
        Intersection? camera;
        try {
          camera = await _cameraById(cameraId);
        } catch (_) {
          camera = null;
        }
        camera ??= Intersection(
          cameraId: cameraId,
          intersection: (undo['intersection'] ?? cameraId).toString(),
          latitude: (undo['latitude'] as num?)?.toDouble(),
          longitude: (undo['longitude'] as num?)?.toDouble(),
          typicalWeekdayPred: 0,
          typicalWeekendPred: 0,
          typicalWeekdayBand: '',
          typicalWeekendBand: '',
          typicalWeekdayScore: 0,
          typicalWeekendScore: 0,
          actualTestMean: null,
          camMeanPreTest: null,
        );
        await host.saveCamera(camera);
        return 'Undone. ${camera.intersection} is saved again.';
      case 'cancel_alert':
        await host.cancelOneOffAlert((undo['notification_id'] as num).toInt());
        return 'Undone. That alert is cancelled.';
      case 'remove_watch_area':
        await host.removeWatchArea(undo['area_id'].toString());
        return 'Undone. Stopped watching that area.';
      case 'restore_settings':
        final values = (undo['values'] as Map).cast<String, dynamic>();
        // Preset first (it fills URL/model), then explicit
        // model/provider/tier, then the rest.
        final order = [
          'brain_preset',
          'brain_model',
          'brain_provider',
          'brain_local_model',
        ];
        final keys = values.keys.toList()
          ..sort((a, b) {
            final ia = order.indexOf(a);
            final ib = order.indexOf(b);
            return (ia < 0 ? 99 : ia).compareTo(ib < 0 ? 99 : ib);
          });
        for (final key in keys) {
          await host.applySetting(key, values[key].toString());
        }
        return 'Undone. Settings are back how they were.';
      case 'remove_saved_route':
        await host.removeSavedRoute(undo['route_id'].toString());
        return 'Undone. Removed that saved route.';
      case 'replace_saved_route':
        final restored = SavedRoute.fromJson(
          (undo['route'] as Map).cast<String, dynamic>(),
        );
        await host.removeSavedRoute(undo['remove_id'].toString());
        await host.restoreSavedRoute(restored);
        await _transferRouteWatch(undo['remove_id'].toString(), restored.id);
        return 'Undone. Your original route is back.';
      case 'restore_saved_route':
        final route = SavedRoute.fromJson(
          (undo['route'] as Map).cast<String, dynamic>(),
        );
        await host.restoreSavedRoute(route);
        return 'Undone. Your ${route.name} route is back.';
      case 'rename_saved_route':
        await host.renameSavedRoute(
          undo['route_id'].toString(),
          undo['name'].toString(),
        );
        return 'Undone. Route name is back to ${undo['name']}.';
      case 'add_watch_area':
        await host.addWatchArea(
          name: undo['name'].toString(),
          latitude: (undo['latitude'] as num).toDouble(),
          longitude: (undo['longitude'] as num).toDouble(),
          radiusM: (undo['radius_m'] as num).toDouble(),
        );
        return 'Undone. Watching ${undo['name']} again.';
      case 'restore_route_watch':
        final watchHost = host;
        if (watchHost is! RouteWatchHost) {
          throw StateError('route watch host unavailable');
        }
        final prior = undo['watch'];
        if (prior == null) {
          await (watchHost as RouteWatchHost).removeRouteWatch(
            undo['route_id'].toString(),
          );
          return 'Undone. That route is no longer watched.';
        }
        await (watchHost as RouteWatchHost).setRouteWatch(
          RouteWatch.fromJson((prior as Map).cast<String, dynamic>()),
        );
        return 'Undone. Your route watch is back how it was.';
      default:
        throw StateError('unknown undo op');
    }
  }

  Future<Intersection> _cameraById(String? cameraId) async {
    final cameras = await host.cameras();
    for (final camera in cameras) {
      if (camera.cameraId == cameraId) return camera;
    }
    throw StateError('camera $cameraId no longer exists');
  }

  DateTime _alertTime(BrainAction action) {
    final now = _now();
    var when = DateTime(
      now.year,
      now.month,
      now.day,
      action.hour ?? now.hour,
      action.minute ?? 0,
    );
    if (action.day == 'tomorrow') {
      when = when.add(const Duration(days: 1));
    } else if (action.day == 'today') {
      // Explicit today, even if the time just passed: schedule
      // for tomorrow is wrong to guess, so a past time today
      // fires in one minute rather than silently moving a day.
      if (!when.isAfter(now)) when = now.add(const Duration(minutes: 1));
    } else if (!when.isAfter(now)) {
      when = when.add(const Duration(days: 1));
    }
    return when;
  }

  String _dayLabel(DateTime when) {
    final now = _now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(when.year, when.month, when.day);
    if (day == today) return ' today';
    if (day == today.add(const Duration(days: 1))) return ' tomorrow';
    return '';
  }

  bool get _isWeekend => _now().weekday >= 6;

  String _typicalBand(Intersection camera) =>
      (_isWeekend ? camera.typicalWeekendBand : camera.typicalWeekdayBand)
          .toLowerCase();

  Future<String> _riskAt(BrainAction action) async {
    final camera = await _cameraById(action.cameraId);
    if (camera.isSpeed) {
      final pred = _isWeekend
          ? camera.typicalWeekendPred
          : camera.typicalWeekdayPred;
      return '${camera.intersection} is a speed camera. Typical risk: '
          '${_typicalBand(camera)}, about ${pred.round()} tickets a day, '
          'based on history.';
    }
    final prediction = await host.predict(camera.cameraId);
    final hour = action.hour;
    if (hour != null) {
      final entry = prediction.hourEntry(hour);
      if (entry != null) {
        return '${camera.intersection} at ${spokenTime(hour, 0)}: '
            'estimate ${entry.band.toLowerCase()}, about '
            '${entry.predictedViolations.toStringAsFixed(1)} tickets '
            'that hour. Hourly values are estimates.';
      }
    }
    final thisHour = prediction.hourEntry(_now().hour);
    final hourly = thisHour == null
        ? ''
        : ' This hour, estimate ${thisHour.band.toLowerCase()}.';
    return '${camera.intersection}: ${prediction.riskLevel.toLowerCase()} '
        'risk today, about ${prediction.dailyPrediction.round()} tickets '
        'expected.$hourly';
  }

  /// Factor-based explanation: the backend's own contributing
  /// factors (history, yesterday, 7-day average, weekend/holiday
  /// pattern), spoken deterministically. The brain chose to ask;
  /// it does not write the explanation.
  Future<String> _explainRisk(BrainAction action) async {
    final camera = await _cameraById(action.cameraId);
    if (camera.isSpeed) {
      final school = camera.typicalSchoolDay;
      final nonSchool = camera.typicalNonSchoolDay;
      final detail = (school != null && nonSchool != null)
          ? ' It averages about ${school.round()} tickets on school days '
                'and ${nonSchool.round()} on other days.'
          : '';
      return '${camera.intersection} is a speed camera with typical '
          '${_typicalBand(camera)} risk, based on its observed history.$detail';
    }
    final prediction = await host.predict(camera.cameraId);
    final factors = prediction.reasons
        .take(3)
        .map((r) => r.replaceAll('/day', ' tickets a day'))
        .join(' ');
    final hour = action.hour;
    final hourly = hour == null
        ? ''
        : () {
            final entry = prediction.hourEntry(hour);
            return entry == null
                ? ''
                : ' At ${spokenTime(hour, 0)} the estimate is '
                      '${entry.band.toLowerCase()} (hourly values are '
                      'estimates).';
          }();
    return '${camera.intersection} is ${prediction.riskLevel.toLowerCase()} '
        'risk today, about ${prediction.dailyPrediction.round()} tickets '
        'expected. $factors$hourly';
  }

  Future<String> _safestDeparture(BrainAction action) async {
    final cameraIds = action.cameraId != null
        ? [action.cameraId!]
        : host.saved().map((s) => s.cameraId).toList();
    if (cameraIds.isEmpty) {
      return 'Save your route cameras first, then I can pick the '
          'safest time to leave.';
    }
    final predictions = <String, Prediction>{};
    for (final id in cameraIds) {
      try {
        predictions[id] = await host.predict(id);
      } catch (_) {
        // Skipped, not zero — safestDepartureHour handles gaps.
      }
    }
    final safest = safestDepartureHour(
      predictions: predictions,
      cameraIds: cameraIds,
      currentHour: _now().hour,
    );
    if (safest == null) {
      return 'I could not load hourly estimates right now.';
    }
    final scope = action.cameraName == null
        ? 'your ${safest.cameraCount} saved cameras'
        : action.cameraName!;
    return 'Safest time to leave: ${spokenTime(safest.hour, 0)}, '
        'based on hourly estimates for $scope.';
  }

  Future<String> _nearestCamera() async {
    final position = await host.position();
    if (position == null) {
      return 'I need your location for the nearest camera. '
          'Check location permission.';
    }
    final cameras = await host.cameras();
    Intersection? best;
    var bestM = double.infinity;
    for (final camera in cameras) {
      if (camera.latitude == null || camera.longitude == null) continue;
      final distance = RouteService.distanceM(
        LatLngPoint(position.latitude, position.longitude),
        LatLngPoint(camera.latitude!, camera.longitude!),
      );
      if (distance < bestM) {
        bestM = distance;
        best = camera;
      }
    }
    if (best == null) return 'I could not load the camera list. Try again.';
    final distanceLabel = bestM >= 1000
        ? '${(bestM / 1000).toStringAsFixed(1)} kilometres'
        : '${bestM.round()} metres';
    final kind = best.isSpeed ? 'speed camera' : 'red light camera';
    return 'Nearest $kind: ${best.intersection}, $distanceLabel away. '
        'Risk today: ${_typicalBand(best)}.';
  }
}
