import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/api/models.dart';
import 'package:redunator/services/area_watch_service.dart';
import 'package:redunator/services/offline_map_service.dart';

Intersection _cam(String id, double lat, double lng, {double score = 0.2}) =>
    Intersection(
      cameraId: id,
      intersection: 'Test & $id',
      latitude: lat,
      longitude: lng,
      typicalWeekdayPred: 1,
      typicalWeekendPred: 1,
      typicalWeekdayBand: 'LOW',
      typicalWeekendBand: 'LOW',
      typicalWeekdayScore: score,
      typicalWeekendScore: score,
      actualTestMean: 1,
      camMeanPreTest: 1,
    );

void main() {
  group('offline pack pin', () {
    test('exact size + sha accepted, anything else rejected', () {
      expect(offlinePackMatchesPin(kOfflinePackBytes, kOfflinePackSha256),
          isTrue);
      expect(offlinePackMatchesPin(kOfflinePackBytes - 1, kOfflinePackSha256),
          isFalse);
      expect(offlinePackMatchesPin(kOfflinePackBytes, 'deadbeef'), isFalse);
    });
    test('pack is hosted on our storage, not a tile CDN', () {
      expect(kOfflinePackUrl, contains('r2.dev/redunator/chicago.pmtiles'));
      expect(kOfflinePackUrl, isNot(contains('tile.openstreetmap.org')));
      expect(kOfflinePackUrl, isNot(contains('google')));
    });
  });

  group('nearestCamera', () {
    final cams = [_cam('a', 41.8781, -87.6298), _cam('b', 41.75, -87.65)];
    test('tap near a camera picks it', () {
      expect(nearestCamera(cams, 41.8782, -87.6299)?.cameraId, 'a');
    });
    test('tap far from every camera picks none', () {
      expect(nearestCamera(cams, 41.0, -87.0), isNull);
    });
  });

  group('offlineStyleJson', () {
    test('renders local pmtiles + cameras + watch areas, no glyphs', () {
      final style = jsonDecode(
        offlineStyleJson(
          packPath: '/data/chicago.pmtiles',
          cameras: [_cam('a', 41.8781, -87.6298, score: 0.9)],
          predictions: const {},
          watchAreas: [
            WatchArea(
              id: '1',
              name: 'Home',
              latitude: 41.8781,
              longitude: -87.6298,
              radiusM: 500,
            ),
          ],
          dark: false,
        ),
      ) as Map<String, dynamic>;
      final sources = style['sources'] as Map<String, dynamic>;
      expect(
        (sources['basemap'] as Map)['url'],
        'pmtiles://file:///data/chicago.pmtiles',
      );
      expect((sources['basemap'] as Map)['attribution'],
          contains('OpenStreetMap'));
      // No text layers => no glyph/sprite downloads => fully offline.
      expect(style.containsKey('glyphs'), isFalse);
      expect(style.containsKey('sprite'), isFalse);
      final layers = style['layers'] as List;
      final ids = layers.map((l) => (l as Map)['id']).toList();
      expect(ids, containsAll(['water', 'roads-major', 'cameras',
          'watch-areas']));
      final camFeatures =
          ((sources['cameras'] as Map)['data'] as Map)['features'] as List;
      expect(camFeatures, hasLength(1));
      // High risk renders red.
      expect(
        ((camFeatures.single as Map)['properties'] as Map)['color'],
        '#f44336',
      );
    });
  });
}
