// Tests for the safest-time-to-leave math: the hour with the lowest
// summed hourly violations across the route's cameras wins; ties go
// to the earliest hour; cameras without hourly data are skipped.
import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/api/routing.dart';
import 'package:redunator/services/route_risk.dart';

Prediction _prediction(String cameraId, List<double> hourlyValues) =>
    Prediction(
      cameraId: cameraId,
      intersection: cameraId,
      latitude: null,
      longitude: null,
      date: '2026-10-15',
      timestamp: null,
      dailyPrediction: hourlyValues.fold(0.0, (a, b) => a + b),
      dailySource: 'model',
      riskScore: 0.5,
      riskLevel: 'MEDIUM',
      confidence: 0.9,
      reasons: const [],
      hourly: hourlyValues
          .asMap()
          .entries
          .map(
            (e) => HourlyEntry(
              hour: e.key,
              predictedViolations: e.value,
              band: 'LOW',
              riskScore: 0.01,
              estimate: true,
            ),
          )
          .toList(),
      hourlyEstimateNote: '',
      hourlyMethod: 'model',
      hourlySum: hourlyValues.fold(0.0, (a, b) => a + b),
      reconciliationError: 0,
      modelVersion: 1,
      nearestDistanceM: null,
    );

void main() {
  group('safestDepartureHour', () {
    test('picks the hour with the lowest summed violations', () {
      // Two cameras: both peak at 15:00, quiet at 03:00.
      final preds = {
        'a': _prediction(
          'a',
          List.generate(24, (h) => h == 15 ? 4.0 : (h == 3 ? 0.2 : 1.0)),
        ),
        'b': _prediction(
          'b',
          List.generate(24, (h) => h == 15 ? 3.0 : (h == 3 ? 0.1 : 1.0)),
        ),
      };
      final s = safestDepartureHour(
        predictions: preds,
        cameraIds: ['a', 'b'],
        currentHour: 15,
      );
      expect(s, isNotNull);
      expect(s!.hour, 3);
      expect(s.nowTotal, closeTo(7.0, 0.001));
      expect(s.safestTotal, closeTo(0.3, 0.001));
      expect(s.cameraCount, 2);
    });

    test('ties go to the earliest hour', () {
      final preds = {'a': _prediction('a', List.filled(24, 1.0))};
      final s = safestDepartureHour(
        predictions: preds,
        cameraIds: ['a'],
        currentHour: 10,
      );
      expect(s!.hour, 0);
      expect(s.nowTotal, 1.0);
      expect(s.safestTotal, 1.0);
    });

    test('cameras without hourly data are skipped', () {
      final withHourly = _prediction('a', List.filled(24, 1.0));
      final withoutHourly = Prediction(
        cameraId: 'b',
        intersection: 'b',
        latitude: null,
        longitude: null,
        date: '2026-10-15',
        timestamp: null,
        dailyPrediction: 9,
        dailySource: 'model',
        riskScore: 0.5,
        riskLevel: 'MEDIUM',
        confidence: 0.9,
        reasons: const [],
        hourly: const [],
        hourlyEstimateNote: '',
        hourlyMethod: 'model',
        hourlySum: 9,
        reconciliationError: 0,
        modelVersion: 1,
        nearestDistanceM: null,
      );
      final s = safestDepartureHour(
        predictions: {'a': withHourly, 'b': withoutHourly},
        cameraIds: ['a', 'b'],
        currentHour: 5,
      );
      expect(s, isNotNull);
      expect(s!.cameraCount, 1);
    });

    test('returns null when no camera has hourly data', () {
      expect(
        safestDepartureHour(
          predictions: {},
          cameraIds: ['a', 'b'],
          currentHour: 5,
        ),
        isNull,
      );
    });
  });

  group('safer route recommendation', () {
    RouteRiskOption opt({
      required int high,
      required double score,
      required double minutes,
      int cameras = 5,
    }) => RouteRiskOption(
      route: RouteResult(
        points: const [],
        distanceM: minutes * 800,
        durationS: minutes * 60,
        source: 'OSRM',
      ),
      cameras: List.filled(
        cameras,
        Intersection(
          cameraId: 'x',
          intersection: 'X',
          latitude: null,
          longitude: null,
          typicalWeekdayPred: 0,
          typicalWeekendPred: 0,
          typicalWeekdayBand: 'HIGH',
          typicalWeekendBand: 'HIGH',
          typicalWeekdayScore: 0,
          typicalWeekendScore: 0,
          actualTestMean: null,
          camMeanPreTest: null,
        ),
      ),
      highCount: high,
      totalScore: score,
    );

    test('fewer HIGH within detour bound wins; trivial drop does not', () {
      final original = opt(high: 3, score: 2.4, minutes: 40);
      final safer = opt(high: 1, score: 1.0, minutes: 46, cameras: 3);
      final trivial = opt(high: 3, score: 2.2, minutes: 41);
      expect(recommendSaferRoute(original, [trivial]), isNull);
      expect(recommendSaferRoute(original, [trivial, safer]), safer);
      expect(
        saferRouteComparison(original, safer),
        contains('2 fewer high-risk cameras'),
      );
      expect(
        saferRouteComparison(original, safer),
        contains('6 minutes longer'),
      );
    });

    test('huge detour is not recommended', () {
      final original = opt(high: 3, score: 2.4, minutes: 40);
      final far = opt(high: 0, score: 0, minutes: 75, cameras: 0);
      expect(recommendSaferRoute(original, [far]), isNull);
    });
  });
}
