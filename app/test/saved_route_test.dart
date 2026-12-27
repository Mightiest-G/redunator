// Saved routes + address geocoding (route saving, part A):
// SavedRoute JSON, SavedRouteService persistence/undo, and the
// Nominatim GeocodeService (Chicago bias, 130 km rejection, cache).
// camerasAlongRoute is covered in routing_test.dart.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:redunator/api/geocoding.dart';
import 'package:redunator/services/saved_route_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _camera = SavedRouteCamera(
  cameraId: '1413',
  name: 'LAKE SHORE DR AND BELMONT',
  band: 'HIGH',
  score: 1.0,
);

SavedRoute _route({String id = 'route_1', String name = 'Work'}) => SavedRoute(
  id: id,
  name: name,
  destinationLabel: '233 S Wacker Dr, Chicago, IL',
  originLabel: 'My location',
  destinationLat: 41.8789,
  destinationLng: -87.6359,
  originLat: 41.9402,
  originLng: -87.6396,
  distanceM: 7100.5,
  durationS: 900.25,
  source: 'OSRM',
  cameras: const [_camera],
  createdAtIso: '2026-12-27T13:49:20.000Z',
);

Future<SavedRoute> _addSample(
  SavedRouteService svc, {
  String name = 'Work',
  String destinationLabel = '233 S Wacker Dr, Chicago, IL',
}) => svc.add(
  name: name,
  destinationLabel: destinationLabel,
  originLabel: 'My location',
  destinationLat: 41.8789,
  destinationLng: -87.6359,
  originLat: 41.9402,
  originLng: -87.6396,
  distanceM: 7100.5,
  durationS: 900.25,
  source: 'OSRM',
  cameras: const [_camera],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('SavedRoute JSON', () {
    test('toJson/fromJson round-trips every field incl. cameras', () {
      final route = _route();
      final restored = SavedRoute.fromJson(
        jsonDecode(jsonEncode(route.toJson())) as Map<String, dynamic>,
      );
      expect(restored, route);
      expect(restored.cameras.single, _camera);
    });

    test('copyWith(name) changes only the name', () {
      final renamed = _route().copyWith(name: 'Home');
      expect(renamed.name, 'Home');
      expect(renamed.id, 'route_1');
      expect(renamed.destinationLabel, '233 S Wacker Dr, Chicago, IL');
      expect(renamed.cameras, [_camera]);
      expect(_route().copyWith().name, 'Work');
    });

    test('fromJson tolerates ints, camelCase, and missing fields', () {
      final route = SavedRoute.fromJson({
        'id': 'route_x',
        'name': 'Sparse',
        'destinationLabel': 'Somewhere',
        'destinationLat': 42, // int stands in for double
        'distanceM': 5000,
        // no cameras, no origin, no created_at
      });
      expect(route.destinationLat, 42.0);
      expect(route.distanceM, 5000.0);
      expect(route.cameras, isEmpty);
      expect(route.originLabel, '');
      expect(route.createdAtIso, '');
    });

    test('fromJson drops camera entries without an id', () {
      final route = SavedRoute.fromJson({
        'id': 'route_x',
        'cameras': [
          {'name': 'no id', 'band': 'LOW', 'score': 0.1},
          {'camera_id': '9', 'name': 'kept', 'band': 'HIGH', 'score': 1},
        ],
      });
      expect(route.cameras.length, 1);
      expect(route.cameras.single.cameraId, '9');
      expect(route.cameras.single.score, 1.0);
    });
  });

  group('SavedRouteService', () {
    test('prefsKey is saved_routes', () {
      expect(SavedRouteService.prefsKey, 'saved_routes');
    });

    test('add returns the route, newest first, and persists it', () async {
      final svc = SavedRouteService();
      await svc.load();
      final first = await _addSample(svc, name: 'First');
      final second = await _addSample(
        svc,
        name: 'Second',
        destinationLabel: 'Millennium Park, Chicago, IL',
      );
      expect(first.id, isNotEmpty);
      expect(first.id, isNot(second.id));
      expect(DateTime.tryParse(first.createdAtIso), isNotNull);
      expect(svc.routes.map((r) => r.name), ['Second', 'First']);
      expect(svc.byId(first.id), first);

      // A fresh instance restores both from storage, order intact.
      final svc2 = SavedRouteService();
      await svc2.load();
      expect(svc2.routes, svc.routes);
      expect(svc2.routes.last.cameras.single, _camera);

      // readPersisted sees the same list without an instance.
      final prefs = await SharedPreferences.getInstance();
      expect(SavedRouteService.readPersisted(prefs), svc.routes);
      expect(prefs.getString('saved_routes'), isNotNull);
    });

    test('blank name falls back to the destination label', () async {
      final svc = SavedRouteService();
      await svc.load();
      final route = await svc.add(
        destinationLabel: 'Navy Pier, Chicago, IL',
        destinationLat: 41.8917,
        destinationLng: -87.6063,
      );
      expect(route.name, 'Navy Pier, Chicago, IL');
      expect(route.cameras, isEmpty);
    });

    test('remove returns the route and restore undoes it in place', () async {
      final svc = SavedRouteService();
      await svc.load();
      await _addSample(svc, name: 'A');
      final b = await _addSample(svc, name: 'B');
      await _addSample(svc, name: 'C');
      expect(svc.routes.map((r) => r.name), ['C', 'B', 'A']);

      final index = svc.routes.indexWhere((r) => r.id == b.id);
      final removed = await svc.remove(b.id);
      expect(removed, b);
      expect(svc.routes.map((r) => r.name), ['C', 'A']);

      expect(await svc.restore(removed!, index: index), isTrue);
      expect(svc.routes.map((r) => r.name), ['C', 'B', 'A']);

      // Restoring an already-saved route does not duplicate it.
      expect(await svc.restore(b), isFalse);
      expect(svc.routes.length, 3);

      // The undo persisted.
      final svc2 = SavedRouteService();
      await svc2.load();
      expect(svc2.routes.map((r) => r.name), ['C', 'B', 'A']);
    });

    test('remove of an unknown id is a no-op returning null', () async {
      final svc = SavedRouteService();
      await svc.load();
      await _addSample(svc);
      expect(await svc.remove('nope'), isNull);
      expect(svc.routes.length, 1);
    });

    test('rename trims, persists, and rejects blank/unknown', () async {
      final svc = SavedRouteService();
      await svc.load();
      final route = await _addSample(svc, name: 'Old');
      expect(await svc.rename(route.id, '  New name  '), isTrue);
      expect(svc.byId(route.id)?.name, 'New name');
      expect(await svc.rename(route.id, '   '), isFalse);
      expect(await svc.rename('nope', 'Whatever'), isFalse);
      expect(svc.byId(route.id)?.name, 'New name');

      final svc2 = SavedRouteService();
      await svc2.load();
      expect(svc2.byId(route.id)?.name, 'New name');
      // Everything else survived the rename.
      expect(svc2.byId(route.id)?.destinationLat, route.destinationLat);
      expect(svc2.byId(route.id)?.cameras.single, _camera);
    });

    test('corrupt persisted data loads as empty, never throws', () async {
      SharedPreferences.setMockInitialValues({'saved_routes': 'not json {'});
      final svc = SavedRouteService();
      await svc.load();
      expect(svc.routes, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(SavedRouteService.readPersisted(prefs), isEmpty);

      SharedPreferences.setMockInitialValues({
        'saved_routes': jsonEncode([
          {'name': 'no id — dropped'},
          _route(id: 'kept').toJson(),
        ]),
      });
      await svc.load();
      expect(svc.routes.map((r) => r.id), ['kept']);
    });

    test('listeners are notified on add/remove/restore/rename', () async {
      final svc = SavedRouteService();
      await svc.load();
      var notifications = 0;
      svc.addListener(() => notifications++);
      final route = await _addSample(svc);
      await svc.rename(route.id, 'Renamed');
      final removed = await svc.remove(route.id);
      await svc.restore(removed!);
      expect(notifications, 4);
    });
  });

  group('GeocodeService', () {
    Map<String, dynamic> nominatimHit(
      String label,
      String lat,
      String lon, {
      String type = 'house',
    }) => {'display_name': label, 'lat': lat, 'lon': lon, 'type': type};

    test('search sends the Nominatim contract and parses results', () async {
      late http.Request seen;
      final svc = GeocodeService(
        httpClient: MockClient((req) async {
          seen = req;
          return http.Response(
            jsonEncode([
              nominatimHit(
                '233, South Wacker Drive, Chicago, IL',
                '41.8789',
                '-87.6359',
              ),
              nominatimHit(
                'Millennium Park, Chicago, IL',
                '41.8826',
                '-87.6226',
                type: 'park',
              ),
            ]),
            200,
          );
        }),
      );
      final results = await svc.search('233 S Wacker Dr');
      expect(seen.url.host, 'nominatim.openstreetmap.org');
      expect(seen.url.path, '/search');
      expect(seen.url.queryParameters['q'], '233 S Wacker Dr');
      expect(seen.url.queryParameters['format'], 'jsonv2');
      expect(seen.url.queryParameters['limit'], '5');
      expect(seen.url.queryParameters['countrycodes'], 'us');
      expect(seen.url.queryParameters['bounded'], '0');
      expect(
        seen.url.queryParameters['viewbox'],
        GeocodeService.chicagoViewbox,
      );
      expect(
        seen.headers['User-Agent'],
        'Redunator/1.0 (Chicago camera risk app)',
      );
      expect(results.length, 2);
      expect(results.first.label, '233, South Wacker Drive, Chicago, IL');
      expect(results.first.lat, closeTo(41.8789, 1e-9));
      expect(results.first.lng, closeTo(-87.6359, 1e-9));
      expect(results.first.type, 'house');
      expect(results.last.type, 'park');
    });

    test('results over 130 km from Chicago are rejected', () async {
      final svc = GeocodeService(
        httpClient: MockClient((req) async {
          return http.Response(
            jsonEncode([
              // Springfield, IL — ~290 km away, same-state decoy.
              nominatimHit(
                'Main Street, Springfield, IL',
                '39.7817',
                '-89.6501',
              ),
              nominatimHit('Main Street, Evanston, IL', '42.0411', '-87.6901'),
            ]),
            200,
          );
        }),
      );
      final results = await svc.search('Main Street');
      expect(results.map((r) => r.label), ['Main Street, Evanston, IL']);
    });

    test('pickChicagoAreaResult picks first in-area, else null', () {
      const springfield = GeocodeResult(
        label: 'Springfield',
        lat: 39.7817,
        lng: -89.6501,
      );
      const evanston = GeocodeResult(
        label: 'Evanston',
        lat: 42.0411,
        lng: -87.6901,
      );
      expect(pickChicagoAreaResult([springfield, evanston]), evanston);
      expect(pickChicagoAreaResult([springfield]), isNull);
      expect(pickChicagoAreaResult(const []), isNull);
      // ~129 km due north of downtown is in; ~131 km is out.
      const justIn = GeocodeResult(
        label: '129 km north',
        lat: chicagoCenterLat + 1.1601,
        lng: chicagoCenterLng,
      );
      const justOut = GeocodeResult(
        label: '131 km north',
        lat: chicagoCenterLat + 1.1781,
        lng: chicagoCenterLng,
      );
      expect(isChicagoAreaResult(justIn), isTrue);
      expect(isChicagoAreaResult(justOut), isFalse);
    });

    test('repeat search is served from the SharedPreferences cache', () async {
      var calls = 0;
      MockClient counting() => MockClient((req) async {
        calls++;
        return http.Response(
          jsonEncode([
            nominatimHit('Navy Pier, Chicago, IL', '41.8917', '-87.6063'),
          ]),
          200,
        );
      });
      final first = await GeocodeService(httpClient: counting())
          .search('Navy Pier');
      expect(calls, 1);
      // A new service instance, differently-cased/spaced query: still
      // a cache hit — no second request (Nominatim policy + speed).
      final second = await GeocodeService(httpClient: counting())
          .search('  navy   pier ');
      expect(calls, 1);
      expect(second, first);

      final prefs = await SharedPreferences.getInstance();
      final cache = jsonDecode(
        prefs.getString('geocode_cache_v1')!,
      ) as Map<String, dynamic>;
      expect(cache.keys, contains('navy pier'));
    });

    test(
      'no Chicago-area match returns [] and caches the empty result',
      () async {
        var calls = 0;
        final svc = GeocodeService(
          httpClient: MockClient((req) async {
            calls++;
            return http.Response(
              jsonEncode([
                nominatimHit(
                  'Main Street, Springfield, IL',
                  '39.7817',
                  '-89.6501',
                ),
              ]),
              200,
            );
          }),
        );
        expect(await svc.search('Main Street Springfield'), isEmpty);
        expect(await svc.search('Main Street Springfield'), isEmpty);
        expect(calls, 1);
      },
    );

    test('blank query makes no request', () async {
      var calls = 0;
      final svc = GeocodeService(
        httpClient: MockClient((req) async {
          calls++;
          return http.Response('[]', 200);
        }),
      );
      expect(await svc.search('   '), isEmpty);
      expect(calls, 0);
    });

    test('HTTP failure throws a plain GeocodingException, uncached', () async {
      var calls = 0;
      final svc = GeocodeService(
        httpClient: MockClient((req) async {
          calls++;
          return http.Response('Service Unavailable', 503);
        }),
      );
      await expectLater(
        svc.search('Navy Pier'),
        throwsA(
          isA<GeocodingException>().having(
            (e) => e.message,
            'message',
            contains('HTTP 503'),
          ),
        ),
      );
      // Failure was not cached: asking again retries the network.
      await expectLater(
        svc.search('Navy Pier'),
        throwsA(isA<GeocodingException>()),
      );
      expect(calls, 2);
    });

    test('network failure throws a plain GeocodingException', () async {
      final svc = GeocodeService(
        httpClient: MockClient((req) async {
          throw http.ClientException('connection refused');
        }),
      );
      await expectLater(
        svc.search('Navy Pier'),
        throwsA(
          isA<GeocodingException>().having(
            (e) => e.toString(),
            'toString',
            contains('Could not reach address search'),
          ),
        ),
      );
    });

    test('malformed entries are skipped, duplicates collapse', () async {
      final svc = GeocodeService(
        httpClient: MockClient((req) async {
          return http.Response(
            jsonEncode([
              {'display_name': '', 'lat': '41.88', 'lon': '-87.63'},
              {'display_name': 'No coords', 'lat': 'x', 'lon': 'y'},
              nominatimHit('Navy Pier, Chicago, IL', '41.8917', '-87.6063'),
              nominatimHit('Navy Pier, Chicago, IL', '41.8917', '-87.6063'),
            ]),
            200,
          );
        }),
      );
      final results = await svc.search('Navy Pier');
      expect(results.length, 1);
      expect(results.single.label, 'Navy Pier, Chicago, IL');
    });

    test('GeocodeResult JSON round-trips', () {
      const result = GeocodeResult(
        label: 'Navy Pier, Chicago, IL',
        lat: 41.8917,
        lng: -87.6063,
        type: 'attraction',
      );
      expect(GeocodeResult.fromJson(result.toJson()), result);
    });
  });
}
