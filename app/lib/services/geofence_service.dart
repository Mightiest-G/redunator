// Native geofencing (OS region monitoring) for Pro background
// proximity alerts + Exclusive area watch.
//
// WHY THIS EXISTS (battery rationale — ranked item #8): the 15-minute
// WorkManager poll wakes the app ~96 times a day whether the user
// moves or not, and every run does a GPS fix plus a backend call.
// OS geofencing inverts that: the fused location provider / hardware
// geofence monitors the regions with batched, low-power location and
// the app process wakes ONLY when a region is actually entered. No
// per-app timer, no GPS fix per cycle, no network call until an
// entry happens. A geofence ENTER therefore replaces up to a
// 15-minutes-late poll cycle for that region with an event-driven
// check — and it fires promptly instead of "whenever the next poll
// happens to run" (polls are best-effort under Doze).
//
// WHAT IT COVERS (scope): the user's pinned regions only —
//   - Pro: one geofence per SAVED intersection, radius = the user's
//     Pro alert distance (the same distance the poll uses).
//   - Exclusive: one geofence per WATCH AREA, radius = the area radius.
// General nearest-camera coverage (cameras the user never saved)
// stays on the poll: registering a geofence per camera in Chicago
// would blow Android's 100-geofence-per-app limit and churn the
// registration on every move.
//
// HOW IT FITS THE STACK (additive, no ecosystem switch): the app
// already uses WorkManager + flutter_local_notifications for
// background alerts, and MainActivity already hosts a MethodChannel
// ("redunator/install"). Geofencing adds a second channel
// ("redunator/geofence") to the same MainActivity, talking to
// Android's GeofencingClient (Play Services Location — already a
// transitive dependency via geolocator). No new Flutter plugin, no
// replacement of the background system. A geofence ENTER is delivered
// to GeofenceBroadcastReceiver, which enqueues a ONE-TIME WorkManager
// run of the EXISTING background check (same task name, same
// dispatcher, same dedupe and notification code) — the geofence is a
// prompt trigger, not a second alert pipeline.
//
// FALLBACK (documented, and the reason the poll is NOT removed):
// the 15-minute poll stays registered and stays the fallback whenever
// geofencing cannot run — Play Services missing, location permission
// below "Allow all the time", registration failure, or the geofence
// being unavailable for any other reason. The poll also still does
// the digest schedule + widget refresh, which geofencing does not.
// Geofencing is best-effort throughout: every failure path returns
// "not active" and never throws into the caller.
//
// PLATFORM LIMITS (documented honestly — do NOT claim more):
// - Needs location "Allow all the time" (Android 10+): geofence
//   transitions are only delivered in the background with it.
//   Android 11+ only grants it from Settings — same flow as the
//   existing background-alerts permission screen.
// - Android drops ALL registered geofences on reboot. They are
//   re-registered on the next app launch (sync runs from
//   _syncProFeatures / save / area changes); until then the 15-minute
//   poll covers alerts. There is no boot receiver: re-registering at
//   boot would need the native side to read Flutter's DataStore prefs,
//   which is version-fragile — the poll fallback is the honest cover.
// - The ENTER trigger is best-effort prompt, not real-time: WorkManager
//   may defer the one-time run under Doze/battery saver, same as the
//   poll. The daily per-camera dedupe in the check means a late or
//   duplicate trigger never double-alerts.
// - ON-DEVICE BEHAVIOR IS UNVERIFIED: no Android device or emulator
//   exists on this VM, so the native registration, the receiver, and
//   the WorkManager trigger have never run on a device. See the
//   verification checklist in GeofenceBroadcastReceiver.kt and the
//   track report before calling this done.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'area_watch_service.dart';
import 'saved_service.dart';

/// MethodChannel name. Must match the channel registered in
/// MainActivity.kt.
const String kGeofenceChannelName = 'redunator/geofence';

/// Android allows at most 100 geofences per app. Saved intersections
/// are registered first, then watch areas; anything past the cap is
/// dropped (the poll still covers it).
const int kMaxGeofences = 100;

/// Android's practical minimum radius for reliable triggering.
/// Anything smaller fires unreliably (and the Pro alert distances
/// are 100 m+, so the clamp only bites on bad input).
const double kMinGeofenceRadiusM = 100;

/// Upper clamp: the largest watch-area radius the UI offers.
const double kMaxGeofenceRadiusM = 2000;

/// SharedPreferences key holding the ids of the geofences last
/// registered with the OS (JSON list of strings), so a later sync can
/// remove stale ones without a remove-all.
const String kGeofenceSyncedIdsKey = 'geofence_synced_ids';

/// Why geofencing is or is not active right now.
enum GeofenceAvailability {
  /// Play Services present and location is "Allow all the time".
  available,

  /// No Play Services (or the native side is missing / errored):
  /// the OS geofencing API cannot run on this device.
  unavailable,

  /// Location permission is below "Allow all the time": the OS would
  /// not deliver transitions while the app is closed.
  permissionDenied,
}

/// What kind of pinned region a geofence guards.
enum GeofenceRegionKind {
  /// A saved intersection (Pro proximity alert).
  savedCamera,

  /// A watch area (Exclusive area watch).
  watchArea,
}

/// One OS geofence: a pinned region the app wants an ENTER event for.
class GeofenceRegion {
  GeofenceRegion({
    required this.id,
    required this.latitude,
    required this.longitude,
    required this.radiusM,
    required this.kind,
    required this.label,
  });

  /// Stable id: `saved:<cameraId>` or `area:<areaId>`. The id is
  /// what the native side reports back on ENTER, and what a later
  /// sync uses to remove a region that no longer exists.
  final String id;
  final double latitude;
  final double longitude;
  final double radiusM;
  final GeofenceRegionKind kind;

  /// Human label (intersection / area name). Sent to native only for
  /// logging; alerts are built from the backend check, not this.
  final String label;

  Map<String, dynamic> toJson() => {
    'id': id,
    'latitude': latitude,
    'longitude': longitude,
    'radius_m': radiusM,
    'kind': kind.name,
    'label': label,
  };
}

/// Pure: builds the geofence set for the current pinned regions.
/// Saved intersections first (Pro), then watch areas (Exclusive
/// only). Cameras without coordinates are skipped; radii are clamped
/// to [kMinGeofenceRadiusM, kMaxGeofenceRadiusM]; the list is capped
/// at [kMaxGeofences] (saved first).
List<GeofenceRegion> buildGeofenceRegions({
  required List<SavedIntersection> saved,
  required List<WatchArea> areas,
  required double alertDistanceM,
  required bool isExclusive,
}) {
  final regions = <GeofenceRegion>[];
  for (final s in saved) {
    if (s.latitude == null || s.longitude == null) continue;
    regions.add(
      GeofenceRegion(
        id: 'saved:${s.cameraId}',
        latitude: s.latitude!,
        longitude: s.longitude!,
        radiusM: alertDistanceM.clamp(
          kMinGeofenceRadiusM,
          kMaxGeofenceRadiusM,
        ),
        kind: GeofenceRegionKind.savedCamera,
        label: s.intersection,
      ),
    );
  }
  if (isExclusive) {
    for (final a in areas) {
      regions.add(
        GeofenceRegion(
          id: 'area:${a.id}',
          latitude: a.latitude,
          longitude: a.longitude,
          radiusM: a.radiusM.clamp(
            kMinGeofenceRadiusM,
            kMaxGeofenceRadiusM,
          ),
          kind: GeofenceRegionKind.watchArea,
          label: a.name,
        ),
      );
    }
  }
  if (regions.length > kMaxGeofences) {
    regions.length = kMaxGeofences;
  }
  return regions;
}

/// Result of one geofence sync. `active` is true only when regions
/// are actually registered with the OS right now.
class GeofenceSyncOutcome {
  const GeofenceSyncOutcome({
    required this.active,
    required this.availability,
    required this.regionCount,
  });

  final bool active;
  final GeofenceAvailability availability;
  final int regionCount;
}

/// Seam over the native geofencing API so tests can fake registration
/// without touching the platform channel.
abstract class GeofenceGateway {
  /// True when the OS geofencing API exists on this device (Play
  /// Services present). False (or an error) on devices without it.
  Future<bool> isAvailable();

  /// Registers [regions] with the OS (replaces any same-id region).
  Future<void> registerGeofences(List<GeofenceRegion> regions);

  /// Removes the geofences with these ids.
  Future<void> removeGeofences(List<String> ids);

  /// Removes every geofence registered under our PendingIntent.
  Future<void> removeAllGeofences();

  /// Raw on-device trigger log (native prefs, written by the
  /// receiver — see GeofenceTriggerLog.kt). One entry per line:
  /// `epochMillis|kind|id1,id2`. Empty when nothing triggered.
  Future<String> triggerLog();

  /// Clears the on-device trigger log.
  Future<void> clearTriggerLog();
}

/// One parsed trigger-log entry.
class GeofenceTriggerEntry {
  const GeofenceTriggerEntry({
    required this.at,
    required this.kind,
    required this.ids,
  });

  final DateTime at;

  /// 'enter' or 'error'.
  final String kind;
  final List<String> ids;

  String get label {
    final t =
        '${at.year}-${at.month.toString().padLeft(2, '0')}-'
        '${at.day.toString().padLeft(2, '0')} '
        '${at.hour.toString().padLeft(2, '0')}:'
        '${at.minute.toString().padLeft(2, '0')}:'
        '${at.second.toString().padLeft(2, '0')}';
    return kind == 'enter'
        ? '$t — entered: ${ids.join(', ')}'
        : '$t — error: ${ids.join(', ')}';
  }
}

/// Pure: parse the raw native trigger log, newest first. Malformed
/// lines are skipped — a corrupt log must never break Settings.
List<GeofenceTriggerEntry> parseGeofenceTriggerLog(String raw) {
  final out = <GeofenceTriggerEntry>[];
  for (final line in raw.split('\n')) {
    final parts = line.trim().split('|');
    if (parts.length < 2) continue;
    final millis = int.tryParse(parts[0]);
    if (millis == null) continue;
    out.add(
      GeofenceTriggerEntry(
        at: DateTime.fromMillisecondsSinceEpoch(millis),
        kind: parts[1],
        ids: parts.length > 2 && parts[2].isNotEmpty
            ? parts[2].split(',')
            : const [],
      ),
    );
  }
  return out.reversed.toList();
}

/// MethodChannel implementation. Talks to the "redunator/geofence"
/// channel in MainActivity.kt — see there for the native side.
class MethodChannelGeofenceGateway implements GeofenceGateway {
  MethodChannelGeofenceGateway({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(kGeofenceChannelName);

  final MethodChannel _channel;

  @override
  Future<bool> isAvailable() async =>
      await _channel.invokeMethod<bool>('isGeofencingAvailable') ?? false;

  @override
  Future<void> registerGeofences(List<GeofenceRegion> regions) async {
    await _channel.invokeMethod('registerGeofences', {
      'regions': regions.map((r) => r.toJson()).toList(),
    });
  }

  @override
  Future<void> removeGeofences(List<String> ids) async {
    await _channel.invokeMethod('removeGeofences', {'ids': ids});
  }

  @override
  Future<void> removeAllGeofences() async {
    await _channel.invokeMethod('removeAllGeofences');
  }

  @override
  Future<String> triggerLog() async =>
      await _channel.invokeMethod<String>('getGeofenceTriggerLog') ?? '';

  @override
  Future<void> clearTriggerLog() async {
    await _channel.invokeMethod('clearGeofenceTriggerLog');
  }
}

/// Owns geofence registration: builds the region set from the pinned
/// lists, diffs it against the last sync, and talks to the OS through
/// [GeofenceGateway]. Every method is best-effort — a failure returns
/// an inactive outcome instead of throwing, because the 15-minute
/// poll is the fallback and must never break over this.
class GeofenceService {
  GeofenceService({
    GeofenceGateway? gateway,
    Future<LocationPermission> Function()? permissionCheck,
  }) : _gateway = gateway ?? MethodChannelGeofenceGateway(),
       _permissionCheck = permissionCheck ?? Geolocator.checkPermission;

  final GeofenceGateway _gateway;
  final Future<LocationPermission> Function() _permissionCheck;

  /// Whether geofencing can run right now: Play Services present AND
  /// location "Allow all the time". Any error reads as unavailable.
  Future<GeofenceAvailability> checkAvailability() async {
    try {
      if (!await _gateway.isAvailable()) {
        return GeofenceAvailability.unavailable;
      }
    } catch (_) {
      return GeofenceAvailability.unavailable;
    }
    try {
      final permission = await _permissionCheck();
      if (permission != LocationPermission.always) {
        return GeofenceAvailability.permissionDenied;
      }
    } catch (_) {
      return GeofenceAvailability.permissionDenied;
    }
    return GeofenceAvailability.available;
  }

  /// Registers the current pinned regions with the OS, or removes
  /// everything when geofencing should be off (toggle off / not Pro).
  /// Stale regions (previously synced, no longer pinned) are removed;
  /// the current set is (re-)registered (same-id re-registration
  /// replaces the old region, so updates to a radius land). Never
  /// throws: on any failure the outcome is inactive and the poll
  /// fallback covers alerts.
  Future<GeofenceSyncOutcome> sync({
    required bool enabled,
    required bool isPro,
    required bool isExclusive,
    required List<SavedIntersection> saved,
    required List<WatchArea> areas,
    required double alertDistanceM,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (!enabled || !isPro) {
      await _removeAllQuietly();
      await prefs.remove(kGeofenceSyncedIdsKey);
      return const GeofenceSyncOutcome(
        active: false,
        availability: GeofenceAvailability.unavailable,
        regionCount: 0,
      );
    }
    final availability = await checkAvailability();
    if (availability != GeofenceAvailability.available) {
      // Do NOT removeAll here: if permission was revoked, Android
      // removes the app's geofences itself; if Play Services is gone,
      // removal would fail anyway. Leave the record so a later sync
      // can diff against it, and let the poll cover alerts.
      return GeofenceSyncOutcome(
        active: false,
        availability: availability,
        regionCount: 0,
      );
    }
    final regions = buildGeofenceRegions(
      saved: saved,
      areas: areas,
      alertDistanceM: alertDistanceM,
      isExclusive: isExclusive,
    );
    try {
      final previous = _readSyncedIds(prefs);
      final currentIds = regions.map((r) => r.id).toSet();
      final stale = previous
          .where((id) => !currentIds.contains(id))
          .toList();
      if (stale.isNotEmpty) {
        await _gateway.removeGeofences(stale);
      }
      if (regions.isNotEmpty) {
        await _gateway.registerGeofences(regions);
      }
      await prefs.setString(
        kGeofenceSyncedIdsKey,
        jsonEncode(currentIds.toList()),
      );
      return GeofenceSyncOutcome(
        active: regions.isNotEmpty,
        availability: availability,
        regionCount: regions.length,
      );
    } catch (_) {
      return GeofenceSyncOutcome(
        active: false,
        availability: availability,
        regionCount: 0,
      );
    }
  }

  /// Ids of the geofences last synced with the OS (Settings test
  /// surface). Empty when nothing is registered.
  Future<List<String>> syncedIds() async {
    final prefs = await SharedPreferences.getInstance();
    return _readSyncedIds(prefs);
  }

  /// Parsed on-device trigger log, newest first. Empty on any
  /// failure (e.g. an older native build without the log).
  Future<List<GeofenceTriggerEntry>> triggerLog() async {
    try {
      return parseGeofenceTriggerLog(await _gateway.triggerLog());
    } catch (_) {
      return [];
    }
  }

  Future<void> clearTriggerLog() async {
    try {
      await _gateway.clearTriggerLog();
    } catch (_) {}
  }

  /// Registers a one-off test geofence at the current spot (Settings
  /// "Register test geofence here"). Because registration uses
  /// INITIAL_TRIGGER_ENTER, standing inside it fires an ENTER within
  /// moments — that entry in the trigger log proves the whole chain
  /// (registration -> OS -> receiver -> log) on this phone. The next
  /// regular sync removes it as stale. Returns false when geofencing
  /// is unavailable or registration fails.
  Future<bool> registerTestGeofence({
    required double latitude,
    required double longitude,
  }) async {
    if (await checkAvailability() != GeofenceAvailability.available) {
      return false;
    }
    try {
      await _gateway.registerGeofences([
        GeofenceRegion(
          id: 'test:here',
          latitude: latitude,
          longitude: longitude,
          radiusM: 150,
          kind: GeofenceRegionKind.savedCamera,
          label: 'Test geofence (Settings)',
        ),
      ]);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Removes all geofences and forgets the synced set. Best-effort.
  Future<void> clear() async {
    await _removeAllQuietly();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(kGeofenceSyncedIdsKey);
    } catch (_) {}
  }

  Future<void> _removeAllQuietly() async {
    try {
      await _gateway.removeAllGeofences();
    } catch (_) {
      // Best-effort: the poll fallback covers alerts either way.
    }
  }

  static List<String> _readSyncedIds(SharedPreferences prefs) {
    final raw = prefs.getString(kGeofenceSyncedIdsKey);
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List).map((e) => e.toString()).toList();
    } catch (_) {
      return [];
    }
  }
}
