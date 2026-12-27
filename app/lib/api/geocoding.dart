// Address search for the Route screen, via OpenStreetMap Nominatim
// (https://nominatim.openstreetmap.org) — free, no API key, the same
// no-key-needed pattern as OSRM routing in lib/api/routing.dart.
//
// NOMINATIM USAGE POLICY (operations.osmfoundation.org/policies/
// nominatim): the public server allows at most 1 request/second, no
// autocomplete/type-ahead, and requires a valid identifying
// User-Agent. So this service is USER-TRIGGERED ONLY: call [search]
// when the user explicitly submits a destination (search button /
// keyboard search action), never per keystroke. Results are cached
// in SharedPreferences so a repeated search costs no request at all.
//
// Results are biased to Chicago (viewbox, unbounded so a nearby
// suburb still resolves) and anything more than 130 km from downtown
// is rejected — Redunator's cameras are all in Chicago, so a
// same-named street in another state is a wrong answer, not a route.
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'routing.dart';

/// One address-search hit: the display [label] to show the user, its
/// coordinates, and Nominatim's [type] (e.g. 'house', 'residential',
/// 'amenity' — may be empty).
class GeocodeResult {
  const GeocodeResult({
    required this.label,
    required this.lat,
    required this.lng,
    this.type = '',
  });

  final String label;
  final double lat;
  final double lng;
  final String type;

  Map<String, dynamic> toJson() => {
    'label': label,
    'lat': lat,
    'lng': lng,
    'type': type,
  };

  factory GeocodeResult.fromJson(Map<String, dynamic> json) => GeocodeResult(
    label: (json['label'] ?? json['display_name'] ?? '').toString(),
    lat: _asDouble(json['lat'] ?? json['latitude']),
    lng: _asDouble(json['lng'] ?? json['lon'] ?? json['longitude']),
    type: (json['type'] ?? '').toString(),
  );

  static double _asDouble(Object? value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  @override
  bool operator ==(Object other) =>
      other is GeocodeResult &&
      other.label == label &&
      other.lat == lat &&
      other.lng == lng &&
      other.type == type;

  @override
  int get hashCode => Object.hash(label, lat, lng, type);

  @override
  String toString() => 'GeocodeResult($label, $lat, $lng, $type)';
}

/// Plain, user-readable geocoding failure. [message] is safe to show
/// as-is (no status codes or exception soup beyond what helps), and
/// [toString] returns it directly so `Text('$e')` reads cleanly.
class GeocodingException implements Exception {
  GeocodingException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Downtown Chicago — the centre every result is measured from. Same
/// coordinates the map/route screens centre on.
const double chicagoCenterLat = 41.8781;
const double chicagoCenterLng = -87.6298;

/// Farthest a result may be from downtown and still count as a
/// Chicago-area destination (130 km reaches the far suburbs and
/// Gary/Joliet/Waukegan, but not Milwaukee or Springfield).
const double chicagoAreaMaxDistanceM = 130000;

/// True when [result] is within [chicagoAreaMaxDistanceM] of downtown.
bool isChicagoAreaResult(GeocodeResult result) =>
    RouteService.distanceM(
      const LatLngPoint(chicagoCenterLat, chicagoCenterLng),
      LatLngPoint(result.lat, result.lng),
    ) <=
    chicagoAreaMaxDistanceM;

/// The first result (Nominatim order = best match first) that is
/// actually in the Chicago area, or null when every result is more
/// than 130 km from downtown — e.g. "Main Street" resolving to
/// another state. Use this when the UI needs a single destination
/// from a result list; [GeocodeService.search] already drops
/// out-of-area results, so this is also the guard for any list that
/// did not come from [search].
GeocodeResult? pickChicagoAreaResult(List<GeocodeResult> results) {
  for (final result in results) {
    if (isChicagoAreaResult(result)) return result;
  }
  return null;
}

class GeocodeService {
  GeocodeService({http.Client? httpClient})
    : _http = httpClient ?? http.Client();

  final http.Client _http;

  /// Identifying User-Agent Nominatim's policy requires. Exact string
  /// — tests pin it.
  static const String userAgent = 'Redunator/1.0 (Chicago camera risk app)';

  /// SharedPreferences key for the query → results cache.
  static const String cacheKey = 'geocode_cache_v1';

  /// Most cached queries kept; oldest are dropped past this.
  static const int maxCachedQueries = 50;

  /// Chicago bounding box as Nominatim viewbox (left,top,right,
  /// bottom = minLng,maxLat,maxLng,minLat). Used with bounded=0, so
  /// it biases ranking toward Chicago without hard-excluding a
  /// result just outside the box.
  static const String chicagoViewbox = '-87.94,42.02,-87.52,41.64';

  /// Search for [query] and return up to 5 Chicago-area results,
  /// best match first. Returns [] for a blank query (no request is
  /// made) and when nothing in the Chicago area matches.
  ///
  /// USER-TRIGGERED ONLY — see the file header. Throws
  /// [GeocodingException] with a plain message on network/HTTP/parse
  /// failure; failures are never cached.
  Future<List<GeocodeResult>> search(String query) async {
    final normalized = _normalize(query);
    if (normalized.isEmpty) return [];

    final cached = await _readCache(normalized);
    if (cached != null) return cached;

    final uri = Uri.https('nominatim.openstreetmap.org', '/search', {
      'format': 'jsonv2',
      'q': query.trim(),
      'limit': '5',
      'countrycodes': 'us',
      'viewbox': chicagoViewbox,
      'bounded': '0',
      'addressdetails': '0',
    });

    final http.Response resp;
    try {
      resp = await _http
          .get(
            uri,
            headers: const {
              'User-Agent': userAgent,
              'Accept': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 15));
    } on TimeoutException {
      throw GeocodingException(
        'Address search timed out. Check your connection and try again.',
      );
    } on http.ClientException {
      throw GeocodingException(
        'Could not reach address search. Check your connection and '
        'try again.',
      );
    }
    if (resp.statusCode != 200) {
      throw GeocodingException(
        'Address search failed (HTTP ${resp.statusCode}). Try again.',
      );
    }

    final List<GeocodeResult> results;
    try {
      results = _parseResults(resp.body);
    } on FormatException {
      throw GeocodingException(
        'Address search returned an unreadable answer. Try again.',
      );
    }
    // Reject anything outside the Chicago area before it can reach
    // the UI or the cache.
    final local = results.where(isChicagoAreaResult).toList();
    await _writeCache(normalized, local);
    return local;
  }

  /// Alias for [search], for call sites that read better as
  /// `geocode(destination)`.
  Future<List<GeocodeResult>> geocode(String query) => search(query);

  static String _normalize(String query) =>
      query.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  /// Parse a Nominatim jsonv2 response. Entries missing a label or
  /// parseable coordinates are skipped; exact duplicates collapse.
  static List<GeocodeResult> _parseResults(String body) {
    final decoded = jsonDecode(body);
    if (decoded is! List) {
      throw const FormatException('Nominatim response is not a list');
    }
    final out = <GeocodeResult>[];
    final seen = <GeocodeResult>{};
    for (final entry in decoded) {
      if (entry is! Map) continue;
      final map = entry.cast<String, dynamic>();
      final label = (map['display_name'] ?? '').toString().trim();
      final lat = double.tryParse((map['lat'] ?? '').toString());
      final lng = double.tryParse((map['lon'] ?? '').toString());
      if (label.isEmpty || lat == null || lng == null) continue;
      final result = GeocodeResult(
        label: label,
        lat: lat,
        lng: lng,
        type: (map['type'] ?? '').toString(),
      );
      if (seen.add(result)) out.add(result);
    }
    return out;
  }

  /// Cached results for [normalizedQuery], or null on a cache miss
  /// (including a missing/corrupt cache — that is a miss, not an
  /// error). A cached empty list is a real hit: "no Chicago-area
  /// match" is worth caching too.
  Future<List<GeocodeResult>?> _readCache(String normalizedQuery) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(cacheKey);
      if (raw == null) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final entry = decoded[normalizedQuery];
      if (entry is! List) return null;
      return entry
          .whereType<Map>()
          .map((e) => GeocodeResult.fromJson(e.cast<String, dynamic>()))
          .where((r) => r.label.isNotEmpty)
          .toList();
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeCache(
    String normalizedQuery,
    List<GeocodeResult> results,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cache = <String, dynamic>{};
      final raw = prefs.getString(cacheKey);
      if (raw != null) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) cache.addAll(decoded.cast<String, dynamic>());
      }
      // Re-insert so this query is the newest; drop oldest past cap.
      cache.remove(normalizedQuery);
      cache[normalizedQuery] = results.map((r) => r.toJson()).toList();
      while (cache.length > maxCachedQueries) {
        cache.remove(cache.keys.first);
      }
      await prefs.setString(cacheKey, jsonEncode(cache));
    } catch (_) {
      // Caching is best-effort: a failed write must not fail a search
      // that already has its answer.
    }
  }
}
