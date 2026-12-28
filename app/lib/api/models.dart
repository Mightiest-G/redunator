// Typed models for every Redunator backend endpoint.
// Field names/shapes follow backend/routers/*.py and
// app/API_REFERENCE.md exactly. No mock data lives in the app.
import 'dart:convert';

/// Error body returned by the backend everywhere:
/// {"error": ..., "message": ...}
class ApiException implements Exception {
  ApiException(this.statusCode, this.error, this.message);
  final int statusCode;
  final String error;
  final String message;

  @override
  String toString() => 'ApiException($statusCode $error: $message)';

  factory ApiException.fromBody(int status, String body) {
    try {
      final Map<String, dynamic> json =
          jsonDecode(body) as Map<String, dynamic>;
      return ApiException(
        status,
        (json['error'] ?? 'error').toString(),
        (json['message'] ?? body).toString(),
      );
    } on FormatException {
      return ApiException(status, 'error', body);
    }
  }
}

class HourlyEntry {
  HourlyEntry({
    required this.hour,
    required this.predictedViolations,
    required this.band,
    required this.riskScore,
    required this.estimate,
  });
  final int hour;
  final double predictedViolations;
  final String band; // LOW / MEDIUM / HIGH (hourly bands)
  final double riskScore; // hourly_prediction / 35 (backend scale)
  final bool estimate; // always true — hourly values are estimates

  factory HourlyEntry.fromJson(Map<String, dynamic> json) => HourlyEntry(
    hour: (json['hour'] as num).toInt(),
    predictedViolations: (json['predicted_violations'] as num).toDouble(),
    band: (json['band'] ?? '').toString(),
    riskScore: (json['risk_score'] as num).toDouble(),
    estimate: json['estimate'] as bool? ?? true,
  );

  Map<String, dynamic> toJson() => {
    'hour': hour,
    'predicted_violations': predictedViolations,
    'band': band,
    'risk_score': riskScore,
    'estimate': estimate,
  };
}

class Prediction {
  Prediction({
    required this.cameraId,
    required this.intersection,
    required this.latitude,
    required this.longitude,
    required this.date,
    required this.timestamp,
    required this.dailyPrediction,
    required this.dailySource,
    required this.riskScore,
    required this.riskLevel,
    required this.confidence,
    required this.reasons,
    required this.hourly,
    required this.hourlyEstimateNote,
    required this.hourlyMethod,
    required this.hourlySum,
    required this.reconciliationError,
    required this.modelVersion,
    required this.nearestDistanceM,
  });
  final String cameraId;
  final String? intersection;
  final double? latitude;
  final double? longitude;
  final String date; // YYYY-MM-DD
  final String? timestamp;
  final double dailyPrediction;
  final String dailySource; // model | pre_test_mean | citywide_mean
  final double riskScore; // clip(daily_prediction / 35, 0, 1) — backend value
  final String riskLevel; // LOW / MEDIUM / HIGH (daily band)
  final double confidence; // heuristic, not a calibrated probability
  final List<String> reasons;
  final List<HourlyEntry> hourly; // 24 entries; every one estimate: true
  final String hourlyEstimateNote;
  final String hourlyMethod;
  final double hourlySum;
  final double reconciliationError;
  final int? modelVersion;
  final double? nearestDistanceM;

  factory Prediction.fromJson(Map<String, dynamic> json) => Prediction(
    cameraId: (json['camera_id'] ?? '').toString(),
    intersection: json['intersection'] as String?,
    latitude: (json['latitude'] as num?)?.toDouble(),
    longitude: (json['longitude'] as num?)?.toDouble(),
    date: (json['date'] ?? '').toString(),
    timestamp: json['timestamp'] as String?,
    dailyPrediction: (json['daily_prediction'] as num).toDouble(),
    dailySource: (json['daily_source'] ?? '').toString(),
    riskScore: (json['risk_score'] as num).toDouble(),
    riskLevel: (json['risk_level'] ?? '').toString(),
    confidence: (json['confidence'] as num).toDouble(),
    reasons: ((json['reasons'] as List?) ?? [])
        .map((e) => e.toString())
        .toList(),
    hourly: ((json['hourly'] as List?) ?? [])
        .map((e) => HourlyEntry.fromJson(e as Map<String, dynamic>))
        .toList(),
    hourlyEstimateNote: (json['hourly_estimate_note'] ?? '').toString(),
    hourlyMethod: (json['hourly_method'] ?? '').toString(),
    hourlySum: (json['hourly_sum'] as num? ?? 0).toDouble(),
    reconciliationError: (json['reconciliation_error'] as num? ?? 0).toDouble(),
    modelVersion: (json['model_version'] as num?)?.toInt(),
    nearestDistanceM: (json['nearest_distance_m'] as num?)?.toDouble(),
  );

  Map<String, dynamic> toJson() => {
    'camera_id': cameraId,
    'intersection': intersection,
    'latitude': latitude,
    'longitude': longitude,
    'date': date,
    'timestamp': timestamp,
    'daily_prediction': dailyPrediction,
    'daily_source': dailySource,
    'risk_score': riskScore,
    'risk_level': riskLevel,
    'confidence': confidence,
    'reasons': reasons,
    'hourly': hourly.map((e) => e.toJson()).toList(),
    'hourly_estimate_note': hourlyEstimateNote,
    'hourly_method': hourlyMethod,
    'hourly_sum': hourlySum,
    'reconciliation_error': reconciliationError,
    'model_version': modelVersion,
    'nearest_distance_m': nearestDistanceM,
  };

  /// The hourly entry for a given hour (0-23), or null if absent.
  HourlyEntry? hourEntry(int hour) {
    for (final e in hourly) {
      if (e.hour == hour) return e;
    }
    return null;
  }
}

class BatchResult {
  BatchResult({
    required this.results,
    required this.count,
    required this.errors,
  });
  final List<Prediction> results;
  final int count;
  final int errors;

  factory BatchResult.fromJson(Map<String, dynamic> json) {
    final List<Prediction> ok = [];
    var errCount = (json['errors'] as num? ?? 0).toInt();
    for (final item in (json['results'] as List? ?? [])) {
      final Map<String, dynamic> m = item as Map<String, dynamic>;
      if (m.containsKey('daily_prediction')) {
        ok.add(Prediction.fromJson(m));
      } else {
        errCount +=
            1; // per-item error object {index, camera_id, error, message}
      }
    }
    return BatchResult(
      results: ok,
      count: (json['count'] as num? ?? ok.length).toInt(),
      errors: errCount,
    );
  }
}

class Intersection {
  Intersection({
    required this.cameraId,
    required this.intersection,
    required this.latitude,
    required this.longitude,
    required this.typicalWeekdayPred,
    required this.typicalWeekendPred,
    required this.typicalWeekdayBand,
    required this.typicalWeekendBand,
    required this.typicalWeekdayScore,
    required this.typicalWeekendScore,
    required this.actualTestMean,
    required this.camMeanPreTest,
    this.cameraType = 'red_light',
    this.typicalSchoolDay,
    this.typicalNonSchoolDay,
    this.dataWindowEnd,
  });
  final String cameraId;
  final String intersection;
  final double? latitude;
  final double? longitude;
  final double typicalWeekdayPred;
  final double typicalWeekendPred;
  final String typicalWeekdayBand;
  final String typicalWeekendBand;
  final double typicalWeekdayScore;
  final double typicalWeekendScore;
  final double? actualTestMean;
  final double? camMeanPreTest;

  /// 'red_light' (model predictions, bands LOW <4 / HIGH >=10/day) or
  /// 'speed' (OBSERVED historical averages from /speed_cameras, bands
  /// LOW <10 / HIGH >=50/day — NOT comparable to red-light bands).
  final String cameraType;

  /// Speed cameras only: observed avg violations on CPS school days /
  /// non-school days, and the end of the data window they came from.
  final double? typicalSchoolDay;
  final double? typicalNonSchoolDay;
  final String? dataWindowEnd;

  bool get isSpeed => cameraType == 'speed';

  factory Intersection.fromJson(Map<String, dynamic> json) => Intersection(
    cameraId: (json['camera_id'] ?? '').toString(),
    intersection: (json['intersection'] ?? '').toString(),
    latitude: (json['latitude'] as num?)?.toDouble(),
    longitude: (json['longitude'] as num?)?.toDouble(),
    typicalWeekdayPred: (json['typical_weekday_pred'] as num? ?? 0).toDouble(),
    typicalWeekendPred: (json['typical_weekend_pred'] as num? ?? 0).toDouble(),
    typicalWeekdayBand: (json['typical_weekday_band'] ?? '').toString(),
    typicalWeekendBand: (json['typical_weekend_band'] ?? '').toString(),
    typicalWeekdayScore: (json['typical_weekday_score'] as num? ?? 0)
        .toDouble(),
    typicalWeekendScore: (json['typical_weekend_score'] as num? ?? 0)
        .toDouble(),
    actualTestMean: (json['actual_test_mean'] as num?)?.toDouble(),
    camMeanPreTest: (json['cam_mean_pre_test'] as num?)?.toDouble(),
    cameraType: (json['camera_type'] ?? 'red_light').toString(),
    typicalSchoolDay: (json['typical_school_day'] as num?)?.toDouble(),
    typicalNonSchoolDay: (json['typical_non_school_day'] as num?)?.toDouble(),
    dataWindowEnd: json['window_end']?.toString(),
  );

  Map<String, dynamic> toJson() => {
    'camera_id': cameraId,
    'intersection': intersection,
    'latitude': latitude,
    'longitude': longitude,
    'typical_weekday_pred': typicalWeekdayPred,
    'typical_weekend_pred': typicalWeekendPred,
    'typical_weekday_band': typicalWeekdayBand,
    'typical_weekend_band': typicalWeekendBand,
    'typical_weekday_score': typicalWeekdayScore,
    'typical_weekend_score': typicalWeekendScore,
    'actual_test_mean': actualTestMean,
    'cam_mean_pre_test': camMeanPreTest,
    'camera_type': cameraType,
    'typical_school_day': typicalSchoolDay,
    'typical_non_school_day': typicalNonSchoolDay,
    'window_end': dataWindowEnd,
  };
}

class TrendDay {
  TrendDay({
    required this.date,
    required this.observedViolations,
    required this.predictedViolations,
  });
  final String date;
  final double? observedViolations;
  final double? predictedViolations;

  factory TrendDay.fromJson(Map<String, dynamic> json) => TrendDay(
    date: (json['date'] ?? '').toString(),
    observedViolations: (json['observed_violations'] as num?)?.toDouble(),
    predictedViolations: (json['predicted_violations'] as num?)?.toDouble(),
  );
}

class ViolationTrends {
  ViolationTrends({
    required this.cameraId,
    required this.intersection,
    required this.granularity,
    required this.note,
    required this.startDate,
    required this.endDate,
    required this.days,
    required this.nDays,
    required this.meanObserved,
    required this.meanPredicted,
    required this.totalObserved,
  });
  final String cameraId;
  final String? intersection;
  final String granularity; // "daily" only — no hourly values
  final String note;
  final String startDate;
  final String endDate;
  final List<TrendDay> days;
  final int nDays;
  final double? meanObserved;
  final double? meanPredicted;
  final double? totalObserved;

  factory ViolationTrends.fromJson(Map<String, dynamic> json) {
    final Map<String, dynamic> summary =
        (json['summary'] as Map?)?.cast<String, dynamic>() ?? {};
    return ViolationTrends(
      cameraId: (json['camera_id'] ?? '').toString(),
      intersection: json['intersection'] as String?,
      granularity: (json['granularity'] ?? 'daily').toString(),
      note: (json['note'] ?? '').toString(),
      startDate: (json['start_date'] ?? '').toString(),
      endDate: (json['end_date'] ?? '').toString(),
      days: ((json['days'] as List?) ?? [])
          .map((e) => TrendDay.fromJson(e as Map<String, dynamic>))
          .toList(),
      nDays: (summary['n_days'] as num? ?? 0).toInt(),
      meanObserved: (summary['mean_observed'] as num?)?.toDouble(),
      meanPredicted: (summary['mean_predicted'] as num?)?.toDouble(),
      totalObserved: (summary['total_observed'] as num?)?.toDouble(),
    );
  }
}

class LiveRisk {
  LiveRisk({
    required this.cameraId,
    required this.intersection,
    required this.distanceM,
    required this.latitude,
    required this.longitude,
    required this.at,
    required this.currentHour,
    required this.date,
    required this.riskScore,
    required this.riskLevel,
    required this.predictedViolationsThisHour,
    required this.dailyPrediction,
    required this.dailyBand,
    required this.dailySource,
    required this.confidence,
    required this.reasons,
    required this.adjustmentApplied,
    required this.adjustmentFactor,
    required this.allSignalsStale,
    required this.estimate,
    required this.hourly,
    this.closuresNearby = const [],
    this.eventsActive = const [],
    this.precipitationMm,
    this.snowfallCm,
    this.windKmh,
    this.weatherFactor = 1.0,
    this.eventSurgeFactor = 1.0,
    this.liveWeatherMultiplier = 1.0,
  });
  final String cameraId;
  final String? intersection;
  final double distanceM;
  final double? latitude;
  final double? longitude;
  final String at;
  final int currentHour; // Chicago hour
  final String date;
  final double riskScore; // current hour / 35
  final String riskLevel; // hourly band of the current hour
  final double predictedViolationsThisHour;
  final double dailyPrediction;
  final String dailyBand;
  final String dailySource;
  final double confidence;
  final List<String> reasons;
  // Live adjustment is EXPERIMENTAL and does NOT ship: the backend
  // always returns adjustment_applied=false, factor=1.0. The app must
  // NOT apply its own live adjustment on top of these values.
  final bool adjustmentApplied;
  final double adjustmentFactor;
  final bool allSignalsStale;
  final bool estimate; // always true
  final List<double> hourly; // float[24], sums to daily_prediction

  // Audit-only context (Phase 2 departure planning reads these;
  // they never change a served number — adjustmentApplied stays
  // false). Closures: CDOT permits near the camera. Events:
  // active nearby events from the backend feed. Weather: live
  // values, null when no fresh signal.
  final List<({String label, int distanceM})> closuresNearby;
  final List<String> eventsActive;
  final double? precipitationMm;
  final double? snowfallCm;
  final double? windKmh;
  final double weatherFactor;
  final double eventSurgeFactor;
  final double liveWeatherMultiplier;

  factory LiveRisk.fromJson(Map<String, dynamic> json) {
    final Map<String, dynamic> adj =
        (json['live_adjustment'] as Map?)?.cast<String, dynamic>() ?? {};
    return LiveRisk(
      cameraId: (json['camera_id'] ?? '').toString(),
      intersection: json['intersection'] as String?,
      distanceM: (json['distance_m'] as num? ?? 0).toDouble(),
      latitude: (json['latitude'] as num?)?.toDouble(),
      longitude: (json['longitude'] as num?)?.toDouble(),
      at: (json['at'] ?? '').toString(),
      currentHour: (json['current_hour'] as num? ?? 0).toInt(),
      date: (json['date'] ?? '').toString(),
      riskScore: (json['risk_score'] as num).toDouble(),
      riskLevel: (json['risk_level'] ?? '').toString(),
      predictedViolationsThisHour:
          (json['predicted_violations_this_hour'] as num? ?? 0).toDouble(),
      dailyPrediction: (json['daily_prediction'] as num).toDouble(),
      dailyBand: (json['daily_band'] ?? '').toString(),
      dailySource: (json['daily_source'] ?? '').toString(),
      confidence: (json['confidence'] as num).toDouble(),
      reasons: ((json['reasons'] as List?) ?? [])
          .map((e) => e.toString())
          .toList(),
      adjustmentApplied: adj['adjustment_applied'] as bool? ?? false,
      adjustmentFactor: (adj['adjustment_factor'] as num? ?? 1).toDouble(),
      allSignalsStale: adj['all_signals_stale'] as bool? ?? false,
      estimate: json['estimate'] as bool? ?? true,
      hourly: ((json['hourly'] as List?) ?? [])
          .map((e) => (e as num).toDouble())
          .toList(),
      closuresNearby: ((adj['closures_nearby'] as List?) ?? [])
          .whereType<Map>()
          .map((c) {
            final closure = (c['closure'] ?? '').toString().toLowerCase();
            final street = (c['street'] ?? '').toString();
            final label = [
              if (closure.isNotEmpty) '$closure closure',
              if (street.isNotEmpty) 'on $street',
            ].join(' ');
            return (
              label: label.isEmpty ? 'a closure' : label,
              distanceM: (c['distance_m'] as num? ?? 0).round(),
            );
          })
          .toList(),
      eventsActive: ((adj['events_active'] as List?) ?? [])
          .whereType<Map>()
          .map((e) => (e['name'] ?? '').toString())
          .where((name) => name.isNotEmpty)
          .toList(),
      precipitationMm:
          ((adj['live_weather'] as Map?)?['precipitation_mm'] as num?)
              ?.toDouble(),
      snowfallCm: ((adj['live_weather'] as Map?)?['snowfall_cm'] as num?)
          ?.toDouble(),
      windKmh: ((adj['live_weather'] as Map?)?['wind_speed_kmh'] as num?)
          ?.toDouble(),
      weatherFactor: (adj['weather_factor'] as num? ?? 1).toDouble(),
      eventSurgeFactor: (adj['event_surge_factor'] as num? ?? 1).toDouble(),
      liveWeatherMultiplier: (adj['live_weather_multiplier'] as num? ?? 1)
          .toDouble(),
    );
  }
}

class Health {
  Health({
    required this.status,
    required this.modelVersion,
    required this.modelFiles,
    required this.modelMetrics,
    required this.latestViolationDate,
  });
  final String status;
  final int modelVersion;
  final Map<String, dynamic> modelFiles;
  final Map<String, dynamic> modelMetrics;
  final String latestViolationDate;

  factory Health.fromJson(Map<String, dynamic> json) {
    final Map<String, dynamic> freshness =
        (json['data_freshness'] as Map?)?.cast<String, dynamic>() ?? {};
    return Health(
      status: (json['status'] ?? '').toString(),
      modelVersion: (json['model_version'] as num? ?? 0).toInt(),
      modelFiles: (json['model_files'] as Map?)?.cast<String, dynamic>() ?? {},
      modelMetrics:
          (json['model_metrics'] as Map?)?.cast<String, dynamic>() ?? {},
      latestViolationDate: (freshness['latest_violation_date'] ?? '')
          .toString(),
    );
  }
}

/// Latest published APK release, from GET /app/latest (see
/// lib/services/update_service.dart). All fields are null when the
/// backend could not reach GitHub (e.g. no token configured) — the
/// [reason] field then says why. The app decides whether an update is
/// available by comparing [build] with its own build number.
class LatestRelease {
  LatestRelease({
    required this.tag,
    required this.build,
    required this.name,
    required this.publishedAt,
    required this.downloadUrl,
    required this.notes,
    required this.reason,
  });
  final String? tag;
  final int? build;
  final String? name;
  final String? publishedAt;
  final String? downloadUrl;
  final String? notes;
  final String? reason;

  factory LatestRelease.fromJson(Map<String, dynamic> json) => LatestRelease(
    tag: (json['tag'] as Object?)?.toString(),
    build: (json['build'] as num?)?.toInt(),
    name: (json['name'] as Object?)?.toString(),
    publishedAt: (json['published_at'] as Object?)?.toString(),
    downloadUrl: (json['download_url'] as Object?)?.toString(),
    notes: (json['notes'] as Object?)?.toString(),
    reason: (json['reason'] as Object?)?.toString(),
  );
}

class UserReport {
  UserReport({
    required this.id,
    required this.createdAt,
    required this.cameraId,
    required this.latitude,
    required this.longitude,
    required this.note,
  });
  final int id;
  final String createdAt;
  final String? cameraId;
  final double? latitude;
  final double? longitude;
  final String? note;

  factory UserReport.fromJson(Map<String, dynamic> json) => UserReport(
    id: (json['id'] as num).toInt(),
    createdAt: (json['created_at'] ?? '').toString(),
    cameraId: json['camera_id'] as String?,
    latitude: (json['latitude'] as num?)?.toDouble(),
    longitude: (json['longitude'] as num?)?.toDouble(),
    note: json['note'] as String?,
  );
}

class UserAlert {
  UserAlert({
    required this.id,
    required this.latitude,
    required this.longitude,
    required this.radiusM,
    required this.threshold,
    required this.thresholdValue,
    required this.name,
    required this.active,
  });
  final int id;
  final double latitude;
  final double longitude;
  final double radiusM;
  final String threshold; // LOW / MEDIUM / HIGH
  final double? thresholdValue;
  final String? name;
  final bool active;

  factory UserAlert.fromJson(Map<String, dynamic> json) => UserAlert(
    id: (json['id'] as num).toInt(),
    latitude: (json['latitude'] as num).toDouble(),
    longitude: (json['longitude'] as num).toDouble(),
    radiusM: (json['radius_m'] as num).toDouble(),
    threshold: (json['threshold'] ?? '').toString(),
    thresholdValue: (json['threshold_value'] as num?)?.toDouble(),
    name: json['name'] as String?,
    active: json['active'] as bool? ?? true,
  );
}

class UserSettings {
  UserSettings({
    required this.userId,
    required this.units,
    required this.alertRadiusM,
    required this.riskThreshold,
    required this.notifications,
    required this.raw,
  });
  final String userId;
  final String units; // metric | imperial
  final double alertRadiusM;
  final String riskThreshold; // LOW / MEDIUM / HIGH
  final Map<String, dynamic> notifications;
  final Map<String, dynamic> raw; // full merged settings map

  factory UserSettings.fromJson(Map<String, dynamic> json) {
    final Map<String, dynamic> s =
        (json['settings'] as Map?)?.cast<String, dynamic>() ?? json;
    return UserSettings(
      userId: (json['user_id'] ?? '').toString(),
      units: (s['units'] ?? 'metric').toString(),
      alertRadiusM: (s['alert_radius_m'] as num? ?? 2000).toDouble(),
      riskThreshold: (s['risk_threshold'] ?? 'MEDIUM').toString(),
      notifications:
          (s['notifications'] as Map?)?.cast<String, dynamic>() ?? {},
      raw: s,
    );
  }
}

class UserFeedback {
  UserFeedback({required this.text, this.rating, this.category});
  final String text;
  final int? rating; // 1..5
  final String? category;

  Map<String, dynamic> toJson() => {
    'text': text,
    if (rating != null) 'rating': rating,
    if (category != null) 'category': category,
  };
}

// ------------------------------------------------------------------
// Live conditions (GET /live/conditions) + camera status + user
// camera reports.
//
// The backend endpoint is newer than the rest of this file and its
// exact payload may still be settling, so the parser is deliberately
// tolerant: nested blocks (weather/traffic/school_zone/cameras) and
// flat spellings both read, unknown keys are ignored, and a missing
// block means "not reported", never an invented value. When the
// endpoint does not exist yet the client returns
// [LiveConditions.unavailable] and every caller degrades to the
// risk-only answer it already had — conditions are additive context,
// they never change a served risk number.
// ------------------------------------------------------------------

/// What a camera is doing right now, as reported by the backend
/// (city feed and/or merged user reports) or by the driver.
enum CameraStatusKind {
  /// Working normally.
  active,

  /// Flashing / warning mode (often school-zone or malfunction).
  flashing,

  /// Out of service / dark / broken.
  outOfService,

  /// Reported gone / removed.
  removed,

  /// A camera the driver spotted that is not in the list yet.
  newlyReported,

  /// No status known.
  unknown,
}

extension CameraStatusKindLabel on CameraStatusKind {
  /// Wire/report spelling ('flashing', 'out', 'removed', 'new'...).
  String get wire => switch (this) {
    CameraStatusKind.active => 'active',
    CameraStatusKind.flashing => 'flashing',
    CameraStatusKind.outOfService => 'out',
    CameraStatusKind.removed => 'removed',
    CameraStatusKind.newlyReported => 'new',
    CameraStatusKind.unknown => 'unknown',
  };

  /// Plain label for chips and speech.
  String get label => switch (this) {
    CameraStatusKind.active => 'active',
    CameraStatusKind.flashing => 'flashing',
    CameraStatusKind.outOfService => 'out of service',
    CameraStatusKind.removed => 'reported removed',
    CameraStatusKind.newlyReported => 'new camera reported',
    CameraStatusKind.unknown => 'status unknown',
  };

  /// True when the status is worth warning a driver about.
  bool get needsAttention =>
      this == CameraStatusKind.flashing ||
      this == CameraStatusKind.outOfService ||
      this == CameraStatusKind.removed ||
      this == CameraStatusKind.newlyReported;
}

/// Normalizes any backend/driver spelling of a camera status.
/// Unknown spellings stay [CameraStatusKind.unknown] — never guessed.
CameraStatusKind cameraStatusKindFromWire(Object? raw) {
  final s = (raw ?? '').toString().trim().toLowerCase().replaceAll(
    RegExp(r'[\s-]+'),
    '_',
  );
  return switch (s) {
    'active' ||
    'on' ||
    'working' ||
    'ok' ||
    'normal' ||
    'enforcing' => CameraStatusKind.active,
    'flashing' ||
    'flash' ||
    'warning' ||
    'blinking' ||
    'amber' => CameraStatusKind.flashing,
    'out' ||
    'out_of_service' ||
    'down' ||
    'broken' ||
    'dark' ||
    'offline' ||
    'inactive' ||
    'not_working' => CameraStatusKind.outOfService,
    'removed' ||
    'gone' ||
    'missing' ||
    'taken_down' => CameraStatusKind.removed,
    'new' ||
    'new_camera' ||
    'newly_reported' ||
    'spotted' => CameraStatusKind.newlyReported,
    _ => CameraStatusKind.unknown,
  };
}

/// One camera's live status. [source] is where the status came from
/// ('city', 'user_report', 'merged'...) when the backend says;
/// [reportedAt] is its ISO timestamp when given.
class CameraStatusInfo {
  const CameraStatusInfo({
    required this.cameraId,
    this.intersection = '',
    this.kind = CameraStatusKind.unknown,
    this.source,
    this.reportedAt,
    this.note,
    this.latitude,
    this.longitude,
  });

  final String cameraId;
  final String intersection;
  final CameraStatusKind kind;
  final String? source;
  final String? reportedAt;
  final String? note;
  final double? latitude;
  final double? longitude;

  factory CameraStatusInfo.fromJson(
    Map<String, dynamic> json,
  ) => CameraStatusInfo(
    cameraId: (json['camera_id'] ?? json['cameraId'] ?? json['id'] ?? '')
        .toString(),
    intersection: (json['intersection'] ?? json['name'] ?? '').toString(),
    kind: cameraStatusKindFromWire(
      json['status'] ?? json['state'] ?? json['report_type'] ?? json['type'],
    ),
    source: (json['source'] as Object?)?.toString(),
    reportedAt:
        (json['observed_at'] ??
                json['reported_at'] ??
                json['updated_at'] ??
                json['at'])
            ?.toString(),
    note: (json['note'] as Object?)?.toString(),
    latitude: (json['latitude'] ?? json['lat']) is num
        ? ((json['latitude'] ?? json['lat']) as num).toDouble()
        : null,
    longitude: (json['longitude'] ?? json['lon'] ?? json['lng']) is num
        ? ((json['longitude'] ?? json['lon'] ?? json['lng']) as num).toDouble()
        : null,
  );

  Map<String, dynamic> toJson() => {
    'camera_id': cameraId,
    'intersection': intersection,
    'status': kind.wire,
    if (source != null) 'source': source,
    if (reportedAt != null) 'reported_at': reportedAt,
    if (note != null) 'note': note,
    if (latitude != null) 'latitude': latitude,
    if (longitude != null) 'longitude': longitude,
  };
}

/// Weather block of /live/conditions. Every field optional: null
/// means the backend did not report it.
class WeatherConditions {
  const WeatherConditions({
    this.summary,
    this.temperatureC,
    this.precipitationMm,
    this.snowfallCm,
    this.windKmh,
    this.visibilityM,
  });

  final String? summary;
  final double? temperatureC;
  final double? precipitationMm;
  final double? snowfallCm;
  final double? windKmh;
  final double? visibilityM;

  bool get hasAny =>
      summary != null ||
      temperatureC != null ||
      precipitationMm != null ||
      snowfallCm != null ||
      windKmh != null ||
      visibilityM != null;

  /// Weather bad enough to warn about before a drive.
  bool get isSevere =>
      (snowfallCm ?? 0) > 0 ||
      (precipitationMm ?? 0) >= 2 ||
      (windKmh ?? 0) >= 50 ||
      (visibilityM != null && visibilityM! < 1000);

  /// Short spoken/display line, or null when nothing was reported.
  String? get spokenLine {
    if (!hasAny) return null;
    final parts = <String>[
      if (summary != null && summary!.isNotEmpty) summary!,
      if ((snowfallCm ?? 0) > 0) 'snow falling',
      if ((precipitationMm ?? 0) >= 0.5 && (snowfallCm ?? 0) <= 0)
        'rain falling',
      if ((windKmh ?? 0) >= 40) 'wind about ${windKmh!.round()} km/h',
      if (visibilityM != null && visibilityM! < 1000) 'low visibility',
      if (temperatureC != null && summary == null)
        'about ${temperatureC!.round()} degrees Celsius',
    ];
    return parts.isEmpty ? null : parts.join(', ');
  }
}

/// Traffic block of /live/conditions.
class TrafficConditions {
  const TrafficConditions({
    this.summary,
    this.level,
    this.delayMinutes,
    this.incidents = const [],
  });

  final String? summary;

  /// 'light' / 'moderate' / 'heavy' / 'severe' when reported.
  final String? level;
  final double? delayMinutes;
  final List<String> incidents;

  bool get hasAny =>
      summary != null ||
      level != null ||
      delayMinutes != null ||
      incidents.isNotEmpty;

  bool get isHeavy =>
      level == 'heavy' ||
      level == 'severe' ||
      (delayMinutes ?? 0) >= 15 ||
      incidents.isNotEmpty;

  String? get spokenLine {
    if (!hasAny) return null;
    final parts = <String>[
      if (summary != null && summary!.isNotEmpty)
        summary!
      else if (level != null)
        'traffic is $level',
      if ((delayMinutes ?? 0) >= 5)
        'about ${delayMinutes!.round()} minutes of delay',
      if (incidents.isNotEmpty)
        incidents.length == 1
            ? 'one incident reported: ${incidents.first}'
            : '${incidents.length} incidents reported',
    ];
    return parts.isEmpty ? null : parts.join(', ');
  }
}

/// School-zone block of /live/conditions. [active] null = not
/// reported; the app never guesses school hours itself.
class SchoolZoneConditions {
  const SchoolZoneConditions({
    this.active,
    this.summary,
    this.zones = const [],
  });

  final bool? active;
  final String? summary;
  final List<String> zones;

  bool get hasAny => active != null || summary != null || zones.isNotEmpty;

  String? get spokenLine {
    if (!hasAny) return null;
    if (summary != null && summary!.isNotEmpty) return summary;
    if (active == true) {
      return zones.isEmpty
          ? 'school zones are active'
          : 'school zones are active near ${zones.take(3).join(', ')}';
    }
    if (active == false) return 'school zones are not active right now';
    return null;
  }
}

/// The /live/conditions payload, parsed tolerantly. [available] is
/// false when the endpoint does not exist yet (404/501) or the
/// backend says conditions are not configured — callers then show
/// risk only and say conditions are unavailable, never invent them.
class LiveConditions {
  const LiveConditions({
    required this.available,
    this.unavailableReason,
    this.at,
    this.weather = const WeatherConditions(),
    this.traffic = const TrafficConditions(),
    this.schoolZone = const SchoolZoneConditions(),
    this.cameras = const [],
    this.advisories = const [],
  });

  factory LiveConditions.unavailable([String? reason]) => LiveConditions(
    available: false,
    unavailableReason:
        reason ?? 'live conditions are not available from the backend yet',
  );

  final bool available;
  final String? unavailableReason;

  /// Backend timestamp for the snapshot, when given.
  final String? at;
  final WeatherConditions weather;
  final TrafficConditions traffic;
  final SchoolZoneConditions schoolZone;

  /// Camera statuses (merged city + user reports, backend-side).
  final List<CameraStatusInfo> cameras;

  /// Plain advisory lines (closures, events, alerts).
  final List<String> advisories;

  CameraStatusInfo? statusFor(String cameraId) {
    for (final c in cameras) {
      if (c.cameraId == cameraId) return c;
    }
    return null;
  }

  /// Statuses for [cameraIds] that need a driver's attention.
  List<CameraStatusInfo> attentionFor(Iterable<String> cameraIds) {
    final wanted = cameraIds.toSet();
    return cameras
        .where((c) => wanted.contains(c.cameraId) && c.kind.needsAttention)
        .toList();
  }

  bool get hasAnyBlock =>
      weather.hasAny ||
      traffic.hasAny ||
      schoolZone.hasAny ||
      cameras.isNotEmpty ||
      advisories.isNotEmpty;

  /// One deterministic spoken summary. [focus] limits it to one
  /// topic ('weather' / 'traffic' / 'school_zone' / 'camera_status'
  /// / 'conditions' for everything). Honest when unavailable/empty.
  String spokenSummary({String focus = 'conditions'}) {
    if (!available) {
      return 'Live conditions are not available from the backend yet, '
          'so I can only give you camera risk right now.';
    }
    final lines = <String>[];
    void add(String? line) {
      if (line != null && line.isNotEmpty) lines.add(line);
    }

    if (focus == 'conditions' || focus == 'weather') {
      add(weather.spokenLine);
    }
    if (focus == 'conditions' || focus == 'traffic') {
      add(traffic.spokenLine);
    }
    if (focus == 'conditions' || focus == 'school_zone') {
      add(schoolZone.spokenLine);
    }
    if (focus == 'conditions' || focus == 'camera_status') {
      final attention = cameras.where((c) => c.kind.needsAttention).toList();
      if (attention.isNotEmpty) {
        final named = attention
            .take(4)
            .map(
              (c) =>
                  '${c.intersection.isEmpty ? 'camera ${c.cameraId}' : c.intersection} '
                  'is ${c.kind.label}',
            )
            .join('; ');
        final more = attention.length > 4
            ? '; and ${attention.length - 4} more'
            : '';
        lines.add('Camera status: $named$more');
      } else if (focus == 'camera_status' && cameras.isNotEmpty) {
        lines.add(
          'All ${cameras.length} cameras I checked are reported active.',
        );
      }
    }
    if (focus == 'conditions') {
      for (final advisory in advisories.take(3)) {
        lines.add(advisory);
      }
    }
    if (lines.isEmpty) {
      return switch (focus) {
        'weather' => 'No weather report came back just now.',
        'traffic' => 'No traffic report came back just now.',
        'school_zone' => 'No school zone report came back just now.',
        'camera_status' => 'No camera status changes are reported right now.',
        _ =>
          'Conditions look ordinary: no weather, traffic, '
              'school zone, or camera status warnings reported.',
      };
    }
    final joined = lines.join('. ');
    return joined.endsWith('.') ? joined : '$joined.';
  }

  factory LiveConditions.fromJson(Map<String, dynamic> json) {
    Map<String, dynamic> block(List<String> keys) {
      for (final key in keys) {
        final value = json[key];
        if (value is Map) return value.cast<String, dynamic>();
      }
      return const {};
    }

    double? num_(Map<String, dynamic> m, List<String> keys) {
      for (final key in keys) {
        final value = m[key] ?? json[key];
        if (value is num) return value.toDouble();
      }
      return null;
    }

    String? str_(Map<String, dynamic> m, List<String> keys) {
      for (final key in keys) {
        final value = m[key] ?? json[key];
        if (value != null && value.toString().trim().isNotEmpty) {
          return value.toString().trim();
        }
      }
      return null;
    }

    List<String> lines_(Object? raw) {
      if (raw is! List) return const [];
      return raw
          .map((e) {
            if (e is Map) {
              return (e['summary'] ??
                      e['label'] ??
                      e['name'] ??
                      e['text'] ??
                      '')
                  .toString()
                  .trim();
            }
            return e.toString().trim();
          })
          .where((s) => s.isNotEmpty)
          .toList();
    }

    // A backend that has the route but no feeds yet may say so.
    if (json['available'] == false || json['configured'] == false) {
      return LiveConditions.unavailable(str_(json, ['reason', 'message']));
    }

    final weatherJson = block(['weather', 'live_weather']);
    final trafficJson = block(['traffic', 'traffic_flow', 'flow']);
    final schoolJson = block(['school_zone', 'school_zones', 'school']);
    final schoolActiveRaw =
        schoolJson['active'] ??
        json['school_zone_active'] ??
        json['school_active'];

    final cameraRaw =
        json['cameras'] ??
        json['camera_status'] ??
        json['camera_statuses'] ??
        json['statuses'];
    final cameras = <CameraStatusInfo>[];
    if (cameraRaw is List) {
      for (final entry in cameraRaw.whereType<Map>()) {
        cameras.add(CameraStatusInfo.fromJson(entry.cast<String, dynamic>()));
      }
    } else if (cameraRaw is Map) {
      // {camera_id: status} or {camera_id: {...}} shapes.
      cameraRaw.forEach((key, value) {
        if (value is Map) {
          cameras.add(
            CameraStatusInfo.fromJson({
              'camera_id': key.toString(),
              ...value.cast<String, dynamic>(),
            }),
          );
        } else {
          cameras.add(
            CameraStatusInfo(
              cameraId: key.toString(),
              kind: cameraStatusKindFromWire(value),
            ),
          );
        }
      });
    }

    return LiveConditions(
      available: true,
      at: str_(json, ['at', 'timestamp', 'updated_at', 'generated_at']),
      weather: WeatherConditions(
        summary: str_(weatherJson, ['summary', 'condition', 'description']),
        temperatureC: num_(weatherJson, [
          'temperature_c',
          'temp_c',
          'temperature',
        ]),
        precipitationMm: num_(weatherJson, ['precipitation_mm', 'precip_mm']),
        snowfallCm: num_(weatherJson, ['snowfall_cm', 'snow_cm']),
        windKmh: num_(weatherJson, ['wind_speed_kmh', 'wind_kmh', 'wind']),
        visibilityM: num_(weatherJson, ['visibility_m', 'visibility']),
      ),
      traffic: TrafficConditions(
        summary: str_(trafficJson, ['summary', 'description']),
        level: str_(trafficJson, [
          'level',
          'congestion',
          'status',
        ])?.toLowerCase(),
        delayMinutes: num_(trafficJson, ['delay_minutes', 'delay_min']),
        incidents: lines_(
          trafficJson['incidents'] ?? json['incidents'] ?? json['closures'],
        ),
      ),
      schoolZone: SchoolZoneConditions(
        active: schoolActiveRaw is bool ? schoolActiveRaw : null,
        summary: str_(schoolJson, ['summary', 'description']),
        zones: lines_(schoolJson['zones'] ?? schoolJson['active_zones']),
      ),
      cameras: cameras,
      advisories: lines_(
        json['advisories'] ?? json['alerts'] ?? json['events'],
      ),
    );
  }
}

/// Result of a user camera report (flashing / out / new / removed).
/// [viaFallback] is true when the structured endpoint does not exist
/// yet and the report went through the older /user_report note path.
class CameraReportResult {
  const CameraReportResult({
    required this.reportType,
    this.id,
    this.viaFallback = false,
  });

  final CameraStatusKind reportType;
  final int? id;
  final bool viaFallback;
}
