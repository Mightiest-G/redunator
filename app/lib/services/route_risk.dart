// Safest-time-to-leave math for the Pro Route tab.
//
// Pure: sums each near-route camera's HOURLY predicted violations per
// hour of day and picks the hour with the lowest total. The hourly
// values are ESTIMATES (see risk.dart) — the "safest hour" is a
// comparison of estimates, not observed hourly violations, and the UI
// says so.
import '../api/models.dart';
import '../api/routing.dart';

class SafestDeparture {
  SafestDeparture({
    required this.hour,
    required this.nowTotal,
    required this.safestTotal,
    required this.cameraCount,
  });

  /// Safest departure hour, 0–23.
  final int hour;

  /// Summed predicted violations/hour across the route's cameras at
  /// [currentHour] (the "now" the user is comparing against).
  final double nowTotal;

  /// Summed predicted violations/hour at [hour].
  final double safestTotal;

  /// Cameras that contributed hourly data (cameras without a
  /// prediction are skipped, not treated as zero).
  final int cameraCount;
}

/// Returns null when no camera has hourly data (nothing to compare).
/// Ties go to the earliest hour.
SafestDeparture? safestDepartureHour({
  required Map<String, Prediction> predictions,
  required List<String> cameraIds,
  required int currentHour,
}) {
  final totals = List<double>.filled(24, 0);
  var used = 0;
  for (final id in cameraIds) {
    final p = predictions[id];
    if (p == null || p.hourly.isEmpty) continue;
    used++;
    for (final e in p.hourly) {
      if (e.hour >= 0 && e.hour < 24) {
        totals[e.hour] += e.predictedViolations;
      }
    }
  }
  if (used == 0) return null;
  var bestHour = 0;
  for (var h = 1; h < 24; h++) {
    if (totals[h] < totals[bestHour]) bestHour = h;
  }
  return SafestDeparture(
    hour: bestHour,
    nowTotal: totals[currentHour.clamp(0, 23)],
    safestTotal: totals[bestHour],
    cameraCount: used,
  );
}

/// One route option scored for safer-route suggestions:
/// cameras crossed (200 m rule, driving order), HIGH-band
/// count, summed typical-weekday score. Lower is safer.
class RouteRiskOption {
  const RouteRiskOption({
    required this.route,
    required this.cameras,
    required this.highCount,
    required this.totalScore,
  });
  final RouteResult route;
  final List<Intersection> cameras;
  final int highCount;
  final double totalScore;
  int get cameraCount => cameras.length;
  double get minutes => route.durationS / 60;
  double get miles => route.distanceM / 1609.34;
}

RouteRiskOption scoreRouteOption(
  RouteResult route,
  List<Intersection> cameras,
) {
  final crossed = camerasAlongRoute(
    route,
    cameras,
  ).map((e) => e.camera).toList();
  return RouteRiskOption(
    route: route,
    cameras: crossed,
    highCount: crossed
        .where((c) => c.typicalWeekdayBand.toUpperCase() == 'HIGH')
        .length,
    totalScore: crossed.fold(0.0, (s, c) => s + c.typicalWeekdayScore),
  );
}

/// Deterministic safer-route pick vs [original]: materially
/// safer means at least one fewer usually-HIGH camera, or a
/// total typical-score drop of 0.7+ with no extra HIGH, and
/// the detour is bounded (<=20 extra minutes and <=50% longer,
/// or <=10 minutes on short routes). Among qualifiers the
/// fewest HIGH, then lowest score, then fastest wins. Null =
/// no materially safer alternative; never a silent swap.
RouteRiskOption? recommendSaferRoute(
  RouteRiskOption original,
  List<RouteRiskOption> alternatives,
) {
  final maxExtraMin = original.minutes < 20 ? 10.0 : 20.0;
  final qualifiers =
      alternatives.where((a) {
        if (identical(a.route, original.route)) return false;
        final extraMin = a.minutes - original.minutes;
        if (extraMin > maxExtraMin) return false;
        if (original.minutes > 0 && a.minutes > original.minutes * 1.5) {
          return false;
        }
        final fewerHigh = a.highCount < original.highCount;
        final bigDrop =
            a.highCount <= original.highCount &&
            original.totalScore - a.totalScore >= 0.7;
        return fewerHigh || bigDrop;
      }).toList()..sort((a, b) {
        var c = a.highCount.compareTo(b.highCount);
        if (c != 0) return c;
        c = a.totalScore.compareTo(b.totalScore);
        if (c != 0) return c;
        return a.minutes.compareTo(b.minutes);
      });
  return qualifiers.isEmpty ? null : qualifiers.first;
}

/// Spoken comparison, e.g. "Safer route exists: 2 fewer
/// high-risk cameras, 4 cameras instead of 7, about 6 minutes
/// longer." Typical risk, stated as such by callers.
String saferRouteComparison(RouteRiskOption original, RouteRiskOption safer) {
  final fewerHigh = original.highCount - safer.highCount;
  final extraMin = (safer.minutes - original.minutes).round();
  final extraMiles = safer.miles - original.miles;
  final parts = <String>[
    if (fewerHigh > 0)
      '$fewerHigh fewer high-risk camera${fewerHigh == 1 ? '' : 's'}',
    '${safer.cameraCount} camera intersection'
        '${safer.cameraCount == 1 ? '' : 's'} instead of '
        '${original.cameraCount}',
    if (extraMin > 0)
      'about $extraMin minute${extraMin == 1 ? '' : 's'} longer'
    else if (extraMin < 0)
      'about ${-extraMin} minute${extraMin == -1 ? '' : 's'} faster'
    else
      'about the same time',
    if (extraMiles.abs() >= 0.5)
      '${extraMiles.abs().toStringAsFixed(1)} miles '
          '${extraMiles > 0 ? 'farther' : 'shorter'}',
  ];
  return 'Safer route exists: ${parts.join(', ')}.';
}
