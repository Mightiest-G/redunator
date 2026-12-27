// Saved routes: a route the user planned (origin → destination, its
// distance/duration, and the cameras along it at save time),
// persisted locally in SharedPreferences — same local-first pattern
// as SavedService (lib/services/saved_service.dart), minus the
// server mirror: there is no backend endpoint for routes, so the
// local list is the only copy.
//
// The camera list is a snapshot taken when the route is saved
// (cameraId/name/band/score), so a saved route still reads correctly
// offline and before the camera list loads. It is NOT refreshed in
// the background; re-saving the route refreshes it.
//
// Order: newest first. [SavedRouteService.restore] puts a removed
// route back (undo) — pass the index it was removed from to restore
// its exact place.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// One camera on a saved route, snapshotted at save time. [band] and
/// [score] are the camera's typical-weekday band (LOW / MEDIUM /
/// HIGH) and 0–1 risk score — the same values the route screen lists.
class SavedRouteCamera {
  const SavedRouteCamera({
    required this.cameraId,
    required this.name,
    required this.band,
    required this.score,
  });

  final String cameraId;
  final String name;
  final String band;
  final double score;

  Map<String, dynamic> toJson() => {
    'camera_id': cameraId,
    'name': name,
    'band': band,
    'score': score,
  };

  factory SavedRouteCamera.fromJson(Map<String, dynamic> json) =>
      SavedRouteCamera(
        cameraId: (json['camera_id'] ?? json['cameraId'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        band: (json['band'] ?? '').toString(),
        score: (json['score'] as num? ?? 0).toDouble(),
      );

  @override
  bool operator ==(Object other) =>
      other is SavedRouteCamera &&
      other.cameraId == cameraId &&
      other.name == name &&
      other.band == band &&
      other.score == score;

  @override
  int get hashCode => Object.hash(cameraId, name, band, score);
}

/// A saved route. [name] is the user's label for it ("Work",
/// "Mom's house"); [destinationLabel]/[originLabel] are the place
/// names as searched/picked. [source] is where the route geometry
/// came from ('OSRM' / 'Google Directions', as in RouteResult).
/// [createdAtIso] is an ISO-8601 timestamp string.
class SavedRoute {
  const SavedRoute({
    required this.id,
    required this.name,
    required this.destinationLabel,
    required this.originLabel,
    required this.destinationLat,
    required this.destinationLng,
    required this.originLat,
    required this.originLng,
    required this.distanceM,
    required this.durationS,
    required this.source,
    required this.cameras,
    required this.createdAtIso,
  });

  final String id;
  final String name;
  final String destinationLabel;
  final String originLabel;
  final double destinationLat;
  final double destinationLng;
  final double originLat;
  final double originLng;
  final double distanceM;
  final double durationS;
  final String source;
  final List<SavedRouteCamera> cameras;
  final String createdAtIso;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'destination_label': destinationLabel,
    'origin_label': originLabel,
    'destination_lat': destinationLat,
    'destination_lng': destinationLng,
    'origin_lat': originLat,
    'origin_lng': originLng,
    'distance_m': distanceM,
    'duration_s': durationS,
    'source': source,
    'cameras': cameras.map((c) => c.toJson()).toList(),
    'created_at': createdAtIso,
  };

  /// Tolerant reader: snake_case (what [toJson] writes) and camelCase
  /// keys both work, ints stand in for doubles, and missing fields
  /// fall back to ''/0/[] rather than throwing — one damaged entry
  /// must not take the whole saved list down with it.
  factory SavedRoute.fromJson(Map<String, dynamic> json) {
    double num_(String snake, String camel) =>
        ((json[snake] ?? json[camel]) as num? ?? 0).toDouble();
    String str(String snake, String camel) =>
        (json[snake] ?? json[camel] ?? '').toString();
    return SavedRoute(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      destinationLabel: str('destination_label', 'destinationLabel'),
      originLabel: str('origin_label', 'originLabel'),
      destinationLat: num_('destination_lat', 'destinationLat'),
      destinationLng: num_('destination_lng', 'destinationLng'),
      originLat: num_('origin_lat', 'originLat'),
      originLng: num_('origin_lng', 'originLng'),
      distanceM: num_('distance_m', 'distanceM'),
      durationS: num_('duration_s', 'durationS'),
      source: (json['source'] ?? '').toString(),
      cameras: ((json['cameras'] as List?) ?? [])
          .whereType<Map>()
          .map((e) => SavedRouteCamera.fromJson(e.cast<String, dynamic>()))
          .where((c) => c.cameraId.isNotEmpty)
          .toList(),
      createdAtIso: str('created_at', 'createdAtIso'),
    );
  }

  SavedRoute copyWith({String? name}) => SavedRoute(
    id: id,
    name: name ?? this.name,
    destinationLabel: destinationLabel,
    originLabel: originLabel,
    destinationLat: destinationLat,
    destinationLng: destinationLng,
    originLat: originLat,
    originLng: originLng,
    distanceM: distanceM,
    durationS: durationS,
    source: source,
    cameras: cameras,
    createdAtIso: createdAtIso,
  );

  @override
  bool operator ==(Object other) =>
      other is SavedRoute &&
      other.id == id &&
      other.name == name &&
      other.destinationLabel == destinationLabel &&
      other.originLabel == originLabel &&
      other.destinationLat == destinationLat &&
      other.destinationLng == destinationLng &&
      other.originLat == originLat &&
      other.originLng == originLng &&
      other.distanceM == distanceM &&
      other.durationS == durationS &&
      other.source == source &&
      listEquals(other.cameras, cameras) &&
      other.createdAtIso == createdAtIso;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    destinationLabel,
    originLabel,
    destinationLat,
    destinationLng,
    originLat,
    originLng,
    distanceM,
    durationS,
    source,
    Object.hashAll(cameras),
    createdAtIso,
  );
}

class SavedRouteService extends ChangeNotifier {
  SavedRouteService();

  /// SharedPreferences key for the saved-route list.
  static const String prefsKey = 'saved_routes';

  /// Reads the persisted routes without an instance (background
  /// isolate / widget refresh). Returns [] on missing or corrupt
  /// data; entries without an id are dropped.
  static List<SavedRoute> readPersisted(SharedPreferences prefs) {
    final raw = prefs.getString(prefsKey);
    if (raw == null) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((e) => SavedRoute.fromJson(e.cast<String, dynamic>()))
          .where((r) => r.id.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  List<SavedRoute> _routes = [];

  /// Saved routes, newest first.
  List<SavedRoute> get routes => List.unmodifiable(_routes);

  SavedRoute? byId(String id) {
    for (final route in _routes) {
      if (route.id == id) return route;
    }
    return null;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _routes = readPersisted(prefs);
    notifyListeners();
  }

  static int _idCounter = 0;

  /// Save a new route and return it (with its generated id and
  /// creation timestamp). A blank/omitted [name] falls back to
  /// [destinationLabel]. The new route goes to the front of
  /// [routes]. Persists before returning.
  Future<SavedRoute> add({
    String? name,
    required String destinationLabel,
    String originLabel = '',
    required double destinationLat,
    required double destinationLng,
    double originLat = 0,
    double originLng = 0,
    double distanceM = 0,
    double durationS = 0,
    String source = '',
    List<SavedRouteCamera> cameras = const [],
  }) async {
    final now = DateTime.now();
    final trimmedName = name?.trim() ?? '';
    final route = SavedRoute(
      // Timestamp + counter: unique even for two saves in the same
      // microsecond, without pulling in a uuid dependency.
      id: 'route_${now.microsecondsSinceEpoch}_${_idCounter++}',
      name: trimmedName.isEmpty ? destinationLabel : trimmedName,
      destinationLabel: destinationLabel,
      originLabel: originLabel,
      destinationLat: destinationLat,
      destinationLng: destinationLng,
      originLat: originLat,
      originLng: originLng,
      distanceM: distanceM,
      durationS: durationS,
      source: source,
      cameras: List.unmodifiable(cameras),
      createdAtIso: now.toUtc().toIso8601String(),
    );
    _routes.insert(0, route);
    await _persist();
    notifyListeners();
    return route;
  }

  /// Remove the route with [id]. Returns the removed route (hand it
  /// to [restore] to undo), or null when no such route exists.
  Future<SavedRoute?> remove(String id) async {
    final index = _routes.indexWhere((r) => r.id == id);
    if (index < 0) return null;
    final removed = _routes.removeAt(index);
    await _persist();
    notifyListeners();
    return removed;
  }

  /// Put a removed route back (undo). Inserts at [index] when given
  /// (clamped to the list bounds), otherwise at the front. A route
  /// whose id is already saved is not duplicated. Returns true when
  /// the route was restored.
  Future<bool> restore(SavedRoute route, {int? index}) async {
    if (byId(route.id) != null) return false;
    final at = (index ?? 0).clamp(0, _routes.length);
    _routes.insert(at, route);
    await _persist();
    notifyListeners();
    return true;
  }

  /// Rename the route with [id]. The name is trimmed; a blank name
  /// or unknown id changes nothing. Returns true when renamed.
  Future<bool> rename(String id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return false;
    final index = _routes.indexWhere((r) => r.id == id);
    if (index < 0) return false;
    _routes[index] = _routes[index].copyWith(name: trimmed);
    await _persist();
    notifyListeners();
    return true;
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      prefsKey,
      jsonEncode(_routes.map((r) => r.toJson()).toList()),
    );
  }
}
