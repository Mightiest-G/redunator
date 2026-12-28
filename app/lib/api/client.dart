// Typed Dart client for the Redunator backend.
// Covers EVERY backend endpoint (see API_REFERENCE.md):
//   POST /predict_risk, POST /predict_risk/batch, GET /intersections,
//   GET /violation_trends, GET /live/risk, GET /live/conditions,
//   GET /live/cameras/status, POST/GET /live/cameras/reports
//   (report falls back to /user_report), POST /user_report,
//   GET /user_report/{id}, GET/POST /user_alerts, DELETE /user_alerts/{id},
//   POST /user_feedback, GET/POST /user_settings, GET /health.
// Base URL is configurable (default is the live Cloud Run service).
// No mock data: tests inject a mock http.Client, the shipped app always hits the
// real backend (or shows an offline/cached state).
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'models.dart';

class RedunatorApiClient {
  RedunatorApiClient({
    required this.baseUrl,
    http.Client? httpClient,
    this.userId = 'anonymous',
    this.apiKey,
    this.authToken,
  }) : _http = httpClient ?? http.Client();

  /// Base URL without a trailing slash, e.g. the Cloud Run service URL.
  final String baseUrl;
  final http.Client _http;

  /// Sent as X-User-Id on user endpoints (backend falls back to the
  /// user_id body field, then "anonymous"). No account system exists.
  final String userId;

  /// Optional X-Api-Key. Only needed if the backend was started with
  /// REDUNATOR_API_KEY set (local-dev gate, not real auth).
  final String? apiKey;

  /// Device JWT (Bearer token) for the protected user endpoints.
  /// Set by the auth wiring (TokenService) after POST /auth/device;
  /// null until then, in which case protected calls return 401.
  /// Mutable on purpose: the token is refreshed in place on expiry.
  String? authToken;

  /// Called (once per request) when a call returns 401, before the
  /// client retries it. The auth wiring sets this to a token refresh
  /// (TokenService.refreshToken). Null = no retry, the 401 surfaces.
  Future<void> Function()? onUnauthorized;

  String get _base => baseUrl.endsWith('/')
      ? baseUrl.substring(0, baseUrl.length - 1)
      : baseUrl;

  Map<String, String> get _headers {
    final h = <String, String>{
      'Content-Type': 'application/json',
      'X-User-Id': userId,
    };
    if (apiKey != null && apiKey!.isNotEmpty) h['X-Api-Key'] = apiKey!;
    if (authToken != null && authToken!.isNotEmpty) {
      h['Authorization'] = 'Bearer $authToken';
    }
    return h;
  }

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = Uri.parse(_base);
    return base.replace(path: '${base.path}$path', queryParameters: query);
  }

  Future<Map<String, dynamic>> _getJson(Uri uri) async {
    final resp = await _send(() => _http.get(uri, headers: _headers));
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    }
    return jsonDecode(resp.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _postJson(
    Uri uri,
    Map<String, dynamic> body,
  ) async {
    final resp = await _send(
      () => _http.post(uri, headers: _headers, body: jsonEncode(body)),
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    }
    return jsonDecode(resp.body) as Map<String, dynamic>;
  }

  /// Sends one request, retrying ONCE after a 401 if an
  /// onUnauthorized handler is set (it refreshes the device token;
  /// headers are re-read on the retry so the fresh token is sent).
  /// No retry for any other status, and never more than one retry.
  Future<http.Response> _send(Future<http.Response> Function() attempt) async {
    var resp = await attempt();
    if (resp.statusCode == 401 && onUnauthorized != null) {
      await onUnauthorized!();
      resp = await attempt();
    }
    return resp;
  }

  // ------------------------------------------------------------------
  // POST /auth/device — mints a device JWT. Public endpoint; does NOT
  // go through _send (there is no token to refresh yet, and a 503
  // means the backend has no JWT secret configured — retrying a mint
  // would not help). Returns {access_token, token_type, expires_in}.
  // ------------------------------------------------------------------
  Future<Map<String, dynamic>> issueDeviceToken(String deviceId) async {
    final resp = await _http.post(
      _uri('/auth/device'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'device_id': deviceId}),
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    }
    return jsonDecode(resp.body) as Map<String, dynamic>;
  }

  // ------------------------------------------------------------------
  // GET /health (exempt from rate limiting)
  // ------------------------------------------------------------------
  Future<Health> getHealth() async {
    final json = await _getJson(_uri('/health'));
    return Health.fromJson(json);
  }

  // ------------------------------------------------------------------
  // GET /app/latest — latest published APK release (update check).
  // Returns tag/build/download URL, or nulls + a reason when the
  // backend cannot reach GitHub (e.g. no token configured).
  // ------------------------------------------------------------------
  Future<LatestRelease> getLatestRelease() async {
    final json = await _getJson(_uri('/app/latest'));
    return LatestRelease.fromJson(json);
  }

  // ------------------------------------------------------------------
  // POST /predict_risk
  // Body: at least one of camera_id OR latitude+longitude.
  // NOTE: the date field is named `timestamp` (ISO-8601), NOT `date`.
  // ------------------------------------------------------------------
  Future<Prediction> predictRisk({
    String? cameraId,
    double? latitude,
    double? longitude,
    DateTime? timestamp,
    String? method,
    bool? demand,
    bool? slowness,
    String? banding,
  }) async {
    final body = <String, dynamic>{};
    if (cameraId != null) body['camera_id'] = cameraId;
    if (latitude != null) body['latitude'] = latitude;
    if (longitude != null) body['longitude'] = longitude;
    if (timestamp != null) body['timestamp'] = timestamp.toIso8601String();
    if (method != null) body['method'] = method;
    if (demand != null) body['demand'] = demand;
    if (slowness != null) body['slowness'] = slowness;
    if (banding != null) body['banding'] = banding;
    final json = await _postJson(_uri('/predict_risk'), body);
    return Prediction.fromJson(json);
  }

  // ------------------------------------------------------------------
  // POST /predict_risk/batch — 1..100 items; one bad item never
  // fails the batch (per-item errors land in BatchResult.errors).
  // ------------------------------------------------------------------
  Future<BatchResult> predictRiskBatch(List<Map<String, dynamic>> items) async {
    final json = await _postJson(_uri('/predict_risk/batch'), {'items': items});
    return BatchResult.fromJson(json);
  }

  // ------------------------------------------------------------------
  // GET /intersections
  // ------------------------------------------------------------------
  Future<List<Intersection>> getIntersections({
    String? query,
    double? minTypicalWeekdayPred,
    double? minTypicalWeekendPred,
    String? band,
    int limit = 300,
    int offset = 0,
  }) async {
    final q = <String, String>{
      'limit': limit.toString(),
      'offset': offset.toString(),
    };
    if (query != null && query.isNotEmpty) q['q'] = query;
    if (minTypicalWeekdayPred != null) {
      q['min_typical_weekday_pred'] = minTypicalWeekdayPred.toString();
    }
    if (minTypicalWeekendPred != null) {
      q['min_typical_weekend_pred'] = minTypicalWeekendPred.toString();
    }
    if (band != null) q['band'] = band;
    final resp = await _send(
      () => _http.get(_uri('/intersections', q), headers: _headers),
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    }
    final List<dynamic> list = jsonDecode(resp.body) as List<dynamic>;
    return list
        .map((e) => Intersection.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  // ------------------------------------------------------------------
  // GET /speed_cameras — speed cameras with OBSERVED historical
  // averages (not predictions; speed bands LOW <10 / HIGH >=50/day
  // are NOT red-light bands). Mapped onto Intersection so the map can
  // render both types; cameraType='speed' distinguishes them and the
  // detail sheet branches on it (no /predict_risk for speed cameras).
  // ------------------------------------------------------------------
  Future<List<Intersection>> getSpeedCameras({int limit = 300}) async {
    final resp = await _send(
      () => _http.get(
        _uri('/speed_cameras', {'limit': limit.toString()}),
        headers: _headers,
      ),
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    }
    final List<dynamic> list = jsonDecode(resp.body) as List<dynamic>;
    return list.map((e) {
      final m = e as Map<String, dynamic>;
      return Intersection(
        cameraId: (m['camera_id'] ?? '').toString(),
        intersection: (m['address'] ?? '').toString(),
        latitude: (m['latitude'] as num?)?.toDouble(),
        longitude: (m['longitude'] as num?)?.toDouble(),
        typicalWeekdayPred: (m['typical_weekday'] as num? ?? 0).toDouble(),
        typicalWeekendPred: (m['typical_weekend'] as num? ?? 0).toDouble(),
        typicalWeekdayBand: (m['weekday_band'] ?? m['band'] ?? '').toString(),
        typicalWeekendBand: (m['weekend_band'] ?? m['band'] ?? '').toString(),
        typicalWeekdayScore: (m['risk_score'] as num? ?? 0).toDouble(),
        typicalWeekendScore: (m['risk_score'] as num? ?? 0).toDouble(),
        actualTestMean: (m['typical_daily'] as num?)?.toDouble(),
        camMeanPreTest: null,
        cameraType: 'speed',
        typicalSchoolDay: (m['typical_school_day'] as num?)?.toDouble(),
        typicalNonSchoolDay: (m['typical_non_school_day'] as num?)?.toDouble(),
        dataWindowEnd: m['window_end']?.toString(),
      );
    }).toList();
  }

  // ------------------------------------------------------------------
  // GET /violation_trends — DAILY granularity only.
  // ------------------------------------------------------------------
  Future<ViolationTrends> getViolationTrends({
    String? cameraId,
    String? intersection,
    DateTime? startDate,
    DateTime? endDate,
  }) async {
    final q = <String, String>{};
    if (cameraId != null) q['camera_id'] = cameraId;
    if (intersection != null) q['intersection'] = intersection;
    if (startDate != null) {
      q['start_date'] = _dateOnly(startDate);
    }
    if (endDate != null) q['end_date'] = _dateOnly(endDate);
    final json = await _getJson(_uri('/violation_trends', q));
    return ViolationTrends.fromJson(json);
  }

  // ------------------------------------------------------------------
  // GET /live/risk — nearest camera to lat/lon.
  // `at` must be timezone-aware if given; defaults to now.
  // ------------------------------------------------------------------
  Future<LiveRisk> getLiveRisk({
    required double latitude,
    required double longitude,
    DateTime? at,
    int? maxDistanceM,
  }) async {
    final q = <String, String>{
      'lat': latitude.toString(),
      'lon': longitude.toString(),
    };
    if (at != null) q['at'] = at.toIso8601String();
    if (maxDistanceM != null) q['max_distance_m'] = maxDistanceM.toString();
    final json = await _getJson(_uri('/live/risk', q));
    return LiveRisk.fromJson(json);
  }

  // ------------------------------------------------------------------
  // POST /user_report — "Report Spike" (201). At least one of
  // camera_id or lat+lon is required.
  // ------------------------------------------------------------------
  Future<UserReport> reportSpike({
    String? cameraId,
    double? latitude,
    double? longitude,
    DateTime? timestamp,
    String? note,
  }) async {
    final body = <String, dynamic>{'user_id': userId};
    if (cameraId != null) body['camera_id'] = cameraId;
    if (latitude != null) body['lat'] = latitude;
    if (longitude != null) body['lon'] = longitude;
    if (timestamp != null) body['timestamp'] = timestamp.toIso8601String();
    if (note != null) body['note'] = note;
    final json = await _postJson(_uri('/user_report'), body);
    return UserReport.fromJson(json);
  }

  Future<UserReport> getUserReport(int id) async {
    final json = await _getJson(_uri('/user_report/$id'));
    return UserReport.fromJson(json);
  }

  // ------------------------------------------------------------------
  // GET /user_alerts, POST /user_alerts, DELETE /user_alerts/{id}
  // ------------------------------------------------------------------
  Future<List<UserAlert>> listUserAlerts({bool activeOnly = true}) async {
    final json = await _getJson(
      _uri('/user_alerts', {
        'user_id': userId,
        'active_only': activeOnly.toString(),
      }),
    );
    final List<dynamic> list = (json['alerts'] as List?) ?? [];
    return list
        .map((e) => UserAlert.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<UserAlert> createUserAlert({
    required double latitude,
    required double longitude,
    double radiusM = 2000,
    String threshold = 'MEDIUM',
    double? thresholdValue,
    String? name,
  }) async {
    final body = <String, dynamic>{
      'user_id': userId,
      'lat': latitude,
      'lon': longitude,
      'radius_m': radiusM,
      'threshold': threshold,
    };
    if (thresholdValue != null) body['threshold_value'] = thresholdValue;
    if (name != null) body['name'] = name;
    final json = await _postJson(_uri('/user_alerts'), body);
    return UserAlert.fromJson(json);
  }

  Future<UserAlert> deleteUserAlert(int id) async {
    final resp = await _send(
      () => _http.delete(_uri('/user_alerts/$id'), headers: _headers),
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    }
    return UserAlert.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  // ------------------------------------------------------------------
  // POST /user_feedback — 201. `text` required; `message` is an
  // accepted alias on the backend (we send `text`).
  // ------------------------------------------------------------------
  Future<Map<String, dynamic>> sendFeedback(UserFeedback feedback) async {
    final body = feedback.toJson()..['user_id'] = userId;
    return _postJson(_uri('/user_feedback'), body);
  }

  // ------------------------------------------------------------------
  // POST /subscriptions/verify — asks the backend to confirm a Play
  // purchase token with the Google Play Developer API. Returns the
  // backend's verdict map: {valid: true/false, product_id, expiry,
  // auto_renewing} — or {valid: null, reason:
  // "play_verification_not_configured"} when the server has no Play
  // credentials yet. Throws ApiException on 401 (no/expired JWT) and
  // other HTTP errors; callers treat that as "verification
  // unavailable", never as proof of a purchase.
  // ------------------------------------------------------------------
  Future<Map<String, dynamic>> verifySubscription({
    required String productId,
    required String purchaseToken,
    required String deviceId,
  }) async {
    return _postJson(_uri('/subscriptions/verify'), {
      'product_id': productId,
      'purchase_token': purchaseToken,
      'device_id': deviceId,
    });
  }

  // ------------------------------------------------------------------
  // GET /user_settings, POST /user_settings (merged over defaults).
  // ------------------------------------------------------------------
  Future<UserSettings> getUserSettings() async {
    final json = await _getJson(_uri('/user_settings', {'user_id': userId}));
    return UserSettings.fromJson(json);
  }

  Future<UserSettings> updateUserSettings(Map<String, dynamic> settings) async {
    final body = <String, dynamic>{'settings': settings, 'user_id': userId};
    final json = await _postJson(_uri('/user_settings'), body);
    return UserSettings.fromJson(json);
  }

  // ------------------------------------------------------------------
  // GET /live/conditions — weather / traffic / school-zone /
  // camera-status context. Newer than the rest of the backend:
  // when the endpoint does not exist yet (404/405/501) this returns
  // LiveConditions.unavailable instead of throwing, so every caller
  // degrades to its risk-only answer. Other failures (offline, 5xx)
  // still throw so callers can say "could not load" honestly.
  //
  // Privacy: callers pass camera ids (public intersections) and,
  // only when the driver explicitly asked about conditions near
  // them, coordinates. Route-watch checks pass camera ids only —
  // no GPS, no route endpoints.
  // ------------------------------------------------------------------
  Future<LiveConditions> getLiveConditions({
    List<String> cameraIds = const [],
    double? latitude,
    double? longitude,
  }) async {
    final q = <String, String>{};
    if (cameraIds.isNotEmpty) q['camera_ids'] = cameraIds.join(',');
    if (latitude != null) q['lat'] = latitude.toString();
    if (longitude != null) q['lon'] = longitude.toString();
    final resp = await _send(
      () => _http.get(_uri('/live/conditions', q), headers: _headers),
    );
    LiveConditions conditions;
    if (resp.statusCode == 404 ||
        resp.statusCode == 405 ||
        resp.statusCode == 501) {
      conditions = LiveConditions.unavailable();
    } else if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    } else {
      final decoded = jsonDecode(resp.body);
      conditions = decoded is Map
          ? LiveConditions.fromJson(decoded.cast<String, dynamic>())
          : LiveConditions.unavailable();
    }
    // Camera status lives on its own endpoint
    // (GET /live/cameras/status): merge it in when conditions
    // carried no camera statuses, so status display/update works
    // whichever endpoint the backend serves first. A status-only
    // answer still counts as available (weather/traffic lines
    // then honestly say no report came back).
    if (conditions.cameras.isEmpty) {
      try {
        final statuses = await getCameraStatuses(cameraIds: cameraIds);
        if (statuses.isNotEmpty) {
          conditions = LiveConditions(
            available: true,
            at: conditions.at,
            weather: conditions.weather,
            traffic: conditions.traffic,
            schoolZone: conditions.schoolZone,
            cameras: statuses,
            advisories: conditions.advisories,
          );
        }
      } catch (_) {
        // Status is additive; conditions stand on their own.
      }
    }
    return conditions;
  }

  // ------------------------------------------------------------------
  // GET /live/cameras/status — merged camera statuses (city feed
  // + user reports). Tolerant reader: a bare list, a
  // {cameras: [...]} / {statuses: [...]} wrapper, or a
  // {camera_id: status} map all parse. 404/405/501 (endpoint not
  // shipped yet) returns [] instead of throwing.
  // ------------------------------------------------------------------
  Future<List<CameraStatusInfo>> getCameraStatuses({
    List<String> cameraIds = const [],
  }) async {
    final q = <String, String>{};
    if (cameraIds.isNotEmpty) q['camera_ids'] = cameraIds.join(',');
    final resp = await _send(
      () => _http.get(_uri('/live/cameras/status', q), headers: _headers),
    );
    if (resp.statusCode == 404 ||
        resp.statusCode == 405 ||
        resp.statusCode == 501) {
      return const [];
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    }
    final decoded = jsonDecode(resp.body);
    final raw = switch (decoded) {
      List() => decoded,
      Map() =>
        decoded['cameras'] ?? decoded['statuses'] ?? decoded['camera_status'],
      _ => null,
    };
    if (raw is List) {
      return raw
          .whereType<Map>()
          .map((e) => CameraStatusInfo.fromJson(e.cast<String, dynamic>()))
          .where((c) => c.cameraId.isNotEmpty)
          .toList();
    }
    if (raw is Map) {
      return [
        for (final entry in raw.entries)
          if (entry.value is Map)
            CameraStatusInfo.fromJson({
              'camera_id': entry.key.toString(),
              ...(entry.value as Map).cast<String, dynamic>(),
            })
          else
            CameraStatusInfo(
              cameraId: entry.key.toString(),
              kind: cameraStatusKindFromWire(entry.value),
            ),
      ];
    }
    if (decoded is Map) {
      // Bare {camera_id: status} map with no wrapper key.
      return [
        for (final entry in decoded.entries)
          CameraStatusInfo(
            cameraId: entry.key.toString(),
            kind: cameraStatusKindFromWire(entry.value),
          ),
      ].where((c) => c.kind != CameraStatusKind.unknown).toList();
    }
    return const [];
  }

  // ------------------------------------------------------------------
  // User camera report: flashing / out of service / new camera /
  // removed. Privacy-safe by construction: the body carries only
  // the report type, the public camera id / intersection name, and
  // the CAMERA's public coordinates when known — never the driver's
  // GPS, route, or device identity. (The X-User-Id header is the
  // app's usual 'anonymous'.)
  //
  // Backend contract: POST /live/cameras/reports with
  // {camera_id, report_type: flashing/out/new/removed,
  // observed_at}. A new-camera report has no camera_id yet, so
  // the intersection name and its public point ride along as
  // extra fields. When the endpoint does not exist yet
  // (404/405/501) the report falls back to the long-standing
  // POST /user_report with a machine-readable note, so a report
  // is never lost just because the endpoint has not shipped.
  // ------------------------------------------------------------------
  Future<CameraReportResult> reportCamera({
    required CameraStatusKind reportType,
    String? cameraId,
    String? intersection,
    double? cameraLatitude,
    double? cameraLongitude,
    DateTime? observedAt,
  }) async {
    final body = <String, dynamic>{
      'camera_id': ?(cameraId == null || cameraId.isEmpty) ? null : cameraId,
      'report_type': reportType.wire,
      'observed_at': (observedAt ?? DateTime.now()).toUtc().toIso8601String(),
      'intersection': ?(intersection == null || intersection.isEmpty)
          ? null
          : intersection,
      'lat': ?cameraLatitude,
      'lon': ?cameraLongitude,
    };
    final resp = await _send(
      () => _http.post(
        _uri('/live/cameras/reports'),
        headers: _headers,
        body: jsonEncode(body),
      ),
    );
    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      int? id;
      try {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map && decoded['id'] is num) {
          id = (decoded['id'] as num).toInt();
        }
      } catch (_) {
        // A 2xx with an odd body still means the report landed.
      }
      return CameraReportResult(reportType: reportType, id: id);
    }
    if (resp.statusCode != 404 &&
        resp.statusCode != 405 &&
        resp.statusCode != 501) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    }
    final fallback = await reportSpike(
      cameraId: cameraId,
      latitude: cameraLatitude,
      longitude: cameraLongitude,
      note:
          'camera_report:${reportType.wire}'
          '${intersection == null || intersection.isEmpty ? '' : ' at $intersection'}',
    );
    return CameraReportResult(
      reportType: reportType,
      id: fallback.id,
      viaFallback: true,
    );
  }

  /// GET /live/cameras/reports — recent user camera reports.
  /// Same tolerant shapes as [getCameraStatuses]; [] when the
  /// endpoint does not exist yet.
  Future<List<CameraStatusInfo>> getCameraReports({
    List<String> cameraIds = const [],
  }) async {
    final q = <String, String>{};
    if (cameraIds.isNotEmpty) q['camera_ids'] = cameraIds.join(',');
    final resp = await _send(
      () => _http.get(_uri('/live/cameras/reports', q), headers: _headers),
    );
    if (resp.statusCode == 404 ||
        resp.statusCode == 405 ||
        resp.statusCode == 501) {
      return const [];
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException.fromBody(resp.statusCode, resp.body);
    }
    final decoded = jsonDecode(resp.body);
    final raw = switch (decoded) {
      List() => decoded,
      Map() => decoded['reports'] ?? decoded['cameras'],
      _ => null,
    };
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => CameraStatusInfo.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  void close() => _http.close();

  static String _dateOnly(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
}
