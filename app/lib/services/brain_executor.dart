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

import '../api/models.dart';
import '../api/routing.dart';
import 'area_watch_service.dart';
import 'brain_action.dart';
import 'brain_planner.dart';
import 'route_risk.dart';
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
  }) async {
    final spoken = <String>[];
    for (var i = 0; i < actions.length; i++) {
      final action = actions[i];
      try {
        final result = await executeOne(
          action,
          departurePlan: departurePlans[i],
          planAlreadySpoken: departurePlans.containsKey(i),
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
      case 'add_watch_area':
        await host.addWatchArea(
          name: undo['name'].toString(),
          latitude: (undo['latitude'] as num).toDouble(),
          longitude: (undo['longitude'] as num).toDouble(),
          radiusM: (undo['radius_m'] as num).toDouble(),
        );
        return 'Undone. Watching ${undo['name']} again.';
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
