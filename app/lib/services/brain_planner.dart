// Redunator AI brain, Phase 2 (2026-12-15): deterministic
// departure / route-approach planning core.
//
// Gabriel approved all three brain phases; Phase 1 built the
// safety core (vocabulary, validator, confirm/undo), Phase 2 is
// planning: "get me to <saved place / camera area> by <time>",
// "plan my drive...", multi-stop requests.
//
// The split of labour is the Phase 1 rule, tightened:
//   * the BRAIN only proposes a validated plan_departure /
//     set_departure_alert action (destination, arrive-by time,
//     stops — all checked against the real camera list and the
//     saved watch areas by brain_action.dart);
//   * THIS FILE computes the departure time deterministically
//     from real numbers: each camera's hourly risk curve
//     (estimates, always labelled), plus the closure / event /
//     weather factors the backend already reports audit-only in
//     /live/risk. Same inputs, same plan, every time.
//   * the spoken plan is built here from those numbers. The
//     brain's own wording is never spoken.
//
// Redunator advises departure and approach; it does NOT do
// turn-by-turn navigation. The spoken plan says so: Maps
// navigates. The drive-time figure is a rough on-device
// estimate (straight-line distance, stated as an estimate) or
// the driver's own stated drive time — never a routed ETA, and
// the driver's position is never sent anywhere to compute it.
//
// Pure Dart, no plugins, no clock reads: fully unit-tested
// headless with fixture data (test/brain_planner_test.dart).
import 'brain_action.dart' show spokenTime;

/// Closure / event / weather context for one camera, from the
/// backend's /live/risk audit block (closures_nearby,
/// events_active, live_weather + the audit factors). These
/// factors are audit-only on the backend — serving math never
/// applies them (adjustment_applied stays false) — so here they
/// only (a) scale a camera's hourly estimate by the backend's
/// own event/weather multiplier when ranking departure times,
/// and (b) add stated buffer minutes for closures and wet
/// weather. They never change a served risk number.
class DepartureFactors {
  const DepartureFactors({
    this.closures = const [],
    this.events = const [],
    this.precipitationMm,
    this.snowfallCm,
    this.windKmh,
    this.riskMultiplier = 1.0,
    this.available = true,
  });

  /// Nearby closures, nearest first: a plain label ("full
  /// closure on 239 S CANAL ST") and its distance in metres.
  final List<({String label, int distanceM})> closures;

  /// Active nearby event names (backend events feed).
  final List<String> events;

  /// Live weather at the current hour; null when no fresh
  /// signal (the backend drops stale weather rather than
  /// serving it, and so do we).
  final double? precipitationMm;
  final double? snowfallCm;
  final double? windKmh;

  /// Backend audit multiplier (event surge x live weather),
  /// 1.0 when nothing applies. Capped in the planner so one
  /// factor can never dominate the ranking.
  final double riskMultiplier;

  /// False when the factor fetch failed; the plan still works
  /// from hourly risk alone and says the check was unavailable.
  final bool available;

  bool get isWet => (precipitationMm ?? 0) > 0 || (snowfallCm ?? 0) > 0;
}

/// One camera on the planned drive, in pass order (stops first,
/// destination last — or the cameras around a saved area).
class PlanCamera {
  const PlanCamera({
    required this.cameraId,
    required this.name,
    required this.hourly,
    this.factors = const DepartureFactors(),
    this.hourlyIsFlatTypical = false,
  });

  final String cameraId;
  final String name;

  /// Predicted violations per hour of day, 24 entries. Hourly
  /// values are ESTIMATES (proxy curve; true hourly labels need
  /// the FOIA data) and are labelled as such when spoken.
  final List<double> hourly;

  final DepartureFactors factors;

  /// True when no hourly curve exists for this camera (speed
  /// cameras, or the prediction fetch failed) and [hourly] is
  /// the typical daily average spread flat. Spoken honestly.
  final bool hourlyIsFlatTypical;

  double atHour(int hour) =>
      hourly.isEmpty ? 0 : hourly[hour.clamp(0, 23) % hourly.length];
}

/// How the drive-time figure was obtained. Spoken, so the
/// driver knows how much to trust it.
enum DriveTimeSource {
  /// The driver said it ("it's a 40 minute drive"); the brain
  /// extracted it and the validator range-checked it.
  driverStated,

  /// Rough on-device estimate from straight-line distance.
  /// Position stays on the phone; nothing is routed or sent.
  distanceEstimate,

  /// No position/coordinate available: a stated assumption.
  assumed,
}

/// A computed departure plan. Every number in [spoken] comes
/// from these fields — real fixture/backend numbers in, plain
/// words out, no brain text anywhere.
class DeparturePlan {
  const DeparturePlan({
    required this.destinationName,
    required this.stopNames,
    required this.departAt,
    required this.arriveBy,
    required this.estimatedArrival,
    required this.driveMinutes,
    required this.driveSource,
    required this.bufferMinutes,
    required this.riskTotal,
    required this.cameraCount,
    required this.hottestCameraName,
    required this.hottestHourValue,
    required this.hottestNextHourValue,
    required this.factorNotes,
    required this.leaveNow,
    required this.lateByMinutes,
    this.latestDepartAt,
    this.latestRiskTotal,
    this.alternativeDepartAt,
    this.alternativeRiskTotal,
  });

  final String destinationName;
  final List<String> stopNames;

  /// Recommended departure.
  final DateTime departAt;

  /// Requested arrival, or null when the driver gave no time
  /// (the planner then picks the calmest departure in the next
  /// few hours and says no arrival time was given).
  final DateTime? arriveBy;

  final DateTime estimatedArrival;
  final int driveMinutes;
  final DriveTimeSource driveSource;

  /// Extra minutes added for closures / wet weather.
  final int bufferMinutes;

  /// Combined hourly estimate across the drive's cameras at
  /// their expected pass hours, at the recommended departure.
  final double riskTotal;
  final int cameraCount;

  /// The camera contributing most at the recommended timing,
  /// its hourly estimate then, and the next hour's (approach
  /// choice: passing it an hour later, when that helps).
  final String? hottestCameraName;
  final double hottestHourValue;
  final double? hottestNextHourValue;

  /// Plain factor lines: closures, events, weather, flat-curve
  /// or factor-unavailable honesty notes. Capped when spoken.
  final List<String> factorNotes;

  /// True when even leaving now cannot make the arrive-by
  /// time on the drive estimate.
  final bool leaveNow;
  final int lateByMinutes;

  /// Latest departure that still makes the arrive-by time, and
  /// its combined estimate (the "leave as late as possible"
  /// alternative). Null when no arrive-by was given.
  final DateTime? latestDepartAt;
  final double? latestRiskTotal;

  /// The other timing worth hearing about: the latest departure
  /// when an earlier one is recommended, an earlier calmer one
  /// when the latest is recommended, or "leave now" when a
  /// later departure is recommended with no arrive-by.
  final DateTime? alternativeDepartAt;
  final double? alternativeRiskTotal;

  String _time(DateTime t, DateTime now) {
    final label = spokenTime(t.hour, t.minute);
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(t.year, t.month, t.day);
    if (day == today) return label;
    if (day == today.add(const Duration(days: 1))) return '$label tomorrow';
    return label;
  }

  /// The spoken plan, one breath: departure, drive estimate,
  /// risk comparison, hottest camera approach, factors, the
  /// estimate label, and the Maps boundary. Deterministic text
  /// from real numbers only.
  String spoken(DateTime now) {
    final parts = <String>[];
    final via = stopNames.isEmpty ? '' : ' via ${stopNames.join(', then ')}';
    if (arriveBy != null) {
      parts.add(
        'Plan for $destinationName$via by ${_time(arriveBy!, now)}: '
        '${leaveNow ? 'leave now' : 'leave at ${_time(departAt, now)}'}.',
      );
    } else {
      parts.add(
        'Plan for $destinationName$via: no arrival time given, so '
        'the calmest departure in the next few hours is '
        '${_time(departAt, now)}.',
      );
    }
    final driveLabel = switch (driveSource) {
      DriveTimeSource.driverStated => 'your $driveMinutes minute drive',
      DriveTimeSource.distanceEstimate =>
        'a rough $driveMinutes minute drive estimate',
      DriveTimeSource.assumed =>
        'an assumed $driveMinutes minute drive, since I could not '
            'measure the distance',
    };
    final buffer = bufferMinutes > 0
        ? ' plus $bufferMinutes minutes of buffer'
        : '';
    parts.add(
      'That is $driveLabel$buffer, arriving about '
      '${_time(estimatedArrival, now)}'
      '${lateByMinutes > 0 ? ', about $lateByMinutes minutes late on that estimate' : ''}.',
    );
    parts.add(
      'Camera risk on that timing: combined hourly estimate about '
      '${riskTotal.toStringAsFixed(1)} across $cameraCount '
      'camera${cameraCount == 1 ? '' : 's'}.',
    );
    if (alternativeDepartAt != null && alternativeRiskTotal != null) {
      final when =
          alternativeDepartAt!.isBefore(now.add(const Duration(minutes: 2)))
          ? 'Leaving now instead'
          : 'Leaving at ${_time(alternativeDepartAt!, now)} instead';
      parts.add(
        '$when totals about ${alternativeRiskTotal!.toStringAsFixed(1)}.',
      );
    }
    if (hottestCameraName != null && hottestHourValue > 0) {
      var line =
          'Hottest camera on the way: $hottestCameraName, estimate '
          '${_band(hottestHourValue)}, about '
          '${hottestHourValue.toStringAsFixed(1)} that hour.';
      final next = hottestNextHourValue;
      if (next != null && next < hottestHourValue * 0.8) {
        line +=
            ' Passing it an hour later drops to about '
            '${next.toStringAsFixed(1)}.';
      }
      parts.add(line);
    }
    for (final note in factorNotes.take(3)) {
      parts.add(note);
    }
    parts.add(
      'Hourly numbers are estimates. Redunator advises departure '
      'and approach; Maps does the navigation.',
    );
    return parts.join(' ');
  }

  /// Hourly band thresholds are the backend's (hourly_bands:
  /// LOW <0.1, MEDIUM 0.1–<0.5, HIGH >=0.5 per hour) — the same
  /// bands the prediction entries carry.
  static String _band(double hourlyValue) =>
      hourlyValue >= 0.5 ? 'high' : (hourlyValue >= 0.1 ? 'medium' : 'low');
}

/// Candidate departures are considered every this many minutes.
const int kPlanCandidateStepMinutes = 15;

/// With an arrive-by time, departures earlier than this before
/// the latest possible departure are not considered — leaving
/// hours early to dodge a camera is not advice, it is a
/// different trip.
const int kPlanEarliestWindowMinutes = 60;

/// Without an arrive-by time, look this far ahead for the
/// calmest departure.
const int kPlanOpenWindowMinutes = 240;

/// An earlier departure is only recommended when it cuts the
/// combined estimate to at most this fraction of the latest
/// departure's. Otherwise leave as late as possible.
const double kPlanEarlyGainThreshold = 0.9;

/// Buffer minutes per nearby closure (capped) and for wet
/// weather. Stated in the spoken plan, never hidden.
const int kPlanClosureBufferMinutes = 5;
const int kPlanMaxClosureBufferMinutes = 15;
const int kPlanWetBufferMinutes = 5;

/// Computes the departure plan deterministically.
///
/// [camerasInOrder] is stops in order, then the destination
/// camera (or the cameras around a saved area, all treated as
/// passed at arrival). Pass times are spread evenly across the
/// drive: stop i of n is passed at (i+1)/(n+1) of the drive,
/// the destination at arrival. That is an approximation and
/// the spoken plan's "rough estimate" language covers it.
///
/// Scoring a candidate departure: sum over cameras of the
/// hourly estimate at the expected pass hour, scaled by the
/// camera's capped backend factor multiplier. Ties go to the
/// latest departure when an arrive-by is given (least time
/// spent waiting at the other end), earliest when it is not.
DeparturePlan computeDeparturePlan({
  required DateTime now,
  required String destinationName,
  required List<String> stopNames,
  required List<PlanCamera> camerasInOrder,
  required DateTime? arriveBy,
  required int driveMinutes,
  required DriveTimeSource driveSource,
}) {
  final stopCount = stopNames.length;
  final closureCount = camerasInOrder.fold<int>(
    0,
    (sum, c) => sum + c.factors.closures.length,
  );
  final wet = camerasInOrder.any((c) => c.factors.isWet);
  final buffer =
      (closureCount * kPlanClosureBufferMinutes).clamp(
        0,
        kPlanMaxClosureBufferMinutes,
      ) +
      (wet ? kPlanWetBufferMinutes : 0);
  final travel = Duration(minutes: driveMinutes + buffer);

  double score(DateTime depart) {
    var total = 0.0;
    for (var i = 0; i < camerasInOrder.length; i++) {
      final camera = camerasInOrder[i];
      // Stops spread across the drive; destination cameras
      // (everything after the stops) are passed at arrival.
      final fraction = i < stopCount ? (i + 1) / (stopCount + 1) : 1.0;
      final passAt = depart.add(
        Duration(minutes: (travel.inMinutes * fraction).round()),
      );
      final multiplier = camera.factors.riskMultiplier.clamp(0.8, 1.5);
      total += camera.atHour(passAt.hour) * multiplier;
    }
    return total;
  }

  DateTime departAt;
  DateTime? latestDepartAt;
  double? latestRisk;
  DateTime? alternativeAt;
  double? alternativeRisk;
  var leaveNow = false;
  var lateBy = 0;

  if (arriveBy != null) {
    final latest = arriveBy.subtract(travel);
    latestDepartAt = latest;
    if (!latest.isAfter(now)) {
      // Even leaving now misses the arrive-by on this estimate.
      // Say so plainly; the alert, if confirmed, fires at once.
      departAt = now;
      leaveNow = true;
      final arrival = now.add(travel);
      lateBy = arrival.difference(arriveBy).inMinutes;
      if (lateBy < 0) lateBy = 0;
      latestRisk = score(latest.isBefore(now) ? now : latest);
    } else {
      latestRisk = score(latest);
      var windowStart = latest.subtract(
        const Duration(minutes: kPlanEarliestWindowMinutes),
      );
      if (windowStart.isBefore(now)) windowStart = now;
      final candidates = <DateTime>[];
      var t = windowStart;
      while (t.isBefore(latest)) {
        candidates.add(t);
        t = t.add(const Duration(minutes: kPlanCandidateStepMinutes));
      }
      candidates.add(latest);
      var best = latest;
      var bestScore = latestRisk;
      for (final candidate in candidates) {
        final s = score(candidate);
        // Strictly better wins; ties keep the later departure.
        if (s < bestScore - 1e-9) {
          best = candidate;
          bestScore = s;
        }
      }
      if (best != latest && bestScore <= latestRisk * kPlanEarlyGainThreshold) {
        departAt = best;
        alternativeAt = latest;
        alternativeRisk = latestRisk;
      } else {
        departAt = latest;
        // Offer the calmest earlier option as the alternative
        // when it is meaningfully different in time.
        if (best != latest && latest.difference(best).inMinutes >= 30) {
          alternativeAt = best;
          alternativeRisk = bestScore;
        }
      }
    }
  } else {
    final candidates = <DateTime>[
      for (
        var m = 0;
        m <= kPlanOpenWindowMinutes;
        m += kPlanCandidateStepMinutes
      )
        now.add(Duration(minutes: m)),
    ];
    var best = candidates.first;
    var bestScore = score(best);
    for (final candidate in candidates.skip(1)) {
      final s = score(candidate);
      if (s < bestScore - 1e-9) {
        best = candidate;
        bestScore = s;
      }
    }
    departAt = best;
    if (best != now) {
      alternativeAt = now;
      alternativeRisk = score(now);
    }
  }

  // Hottest camera at the recommended timing.
  String? hottestName;
  var hottestValue = 0.0;
  double? hottestNext;
  for (var i = 0; i < camerasInOrder.length; i++) {
    final camera = camerasInOrder[i];
    final fraction = i < stopCount ? (i + 1) / (stopCount + 1) : 1.0;
    final passAt = departAt.add(
      Duration(minutes: (travel.inMinutes * fraction).round()),
    );
    final value = camera.atHour(passAt.hour);
    if (value > hottestValue) {
      hottestValue = value;
      hottestName = camera.name;
      hottestNext = camera.atHour((passAt.hour + 1) % 24);
    }
  }

  return DeparturePlan(
    destinationName: destinationName,
    stopNames: stopNames,
    departAt: departAt,
    arriveBy: arriveBy,
    estimatedArrival: departAt.add(travel),
    driveMinutes: driveMinutes,
    driveSource: driveSource,
    bufferMinutes: buffer,
    riskTotal: score(departAt),
    cameraCount: camerasInOrder.length,
    hottestCameraName: hottestName,
    hottestHourValue: hottestValue,
    hottestNextHourValue: hottestNext,
    factorNotes: _factorNotes(camerasInOrder, buffer, wet),
    leaveNow: leaveNow,
    lateByMinutes: lateBy,
    latestDepartAt: latestDepartAt,
    latestRiskTotal: latestRisk,
    alternativeDepartAt: alternativeAt,
    alternativeRiskTotal: alternativeRisk,
  );
}

List<String> _factorNotes(
  List<PlanCamera> cameras,
  int bufferMinutes,
  bool wet,
) {
  final notes = <String>[];
  // Closures: name the nearest one; count the rest.
  final closures = <({String label, int distanceM, String camera})>[
    for (final c in cameras)
      for (final closure in c.factors.closures)
        (label: closure.label, distanceM: closure.distanceM, camera: c.name),
  ]..sort((a, b) => a.distanceM.compareTo(b.distanceM));
  if (closures.isNotEmpty) {
    final first = closures.first;
    final more = closures.length > 1
        ? ' and ${closures.length - 1} more nearby'
        : '';
    notes.add(
      'Closure check: ${first.label}, ${first.distanceM} metres '
      'from ${first.camera}$more; buffer added.',
    );
  }
  final events = <String>{for (final c in cameras) ...c.factors.events}
      .toList();
  if (events.isNotEmpty) {
    notes.add(
      'Event nearby: ${events.first}'
      '${events.length > 1 ? ' and ${events.length - 1} more' : ''}; '
      'expect event traffic near the camera.',
    );
  }
  if (wet) {
    final precip = cameras
        .map((c) => c.factors.precipitationMm)
        .whereType<double>()
        .fold<double>(0, (a, b) => a > b ? a : b);
    final snow = cameras
        .map((c) => c.factors.snowfallCm)
        .whereType<double>()
        .fold<double>(0, (a, b) => a > b ? a : b);
    final what = snow > 0
        ? 'snow is falling'
        : 'rain is falling (${precip.toStringAsFixed(1)} millimetres this hour)';
    notes.add('Weather: $what; buffer added, drive gently.');
  }
  for (final c in cameras) {
    if (c.hourlyIsFlatTypical) {
      notes.add(
        'No hourly curve for ${c.name}; I used its typical daily '
        'average spread flat.',
      );
      break;
    }
  }
  if (cameras.any((c) => !c.factors.available)) {
    notes.add(
      'Closure, event, and weather check was unavailable; this '
      'plan uses hourly estimates only.',
    );
  }
  return notes;
}
