// Deterministic pre-parser tests (Gabriel's phone,
// 2026-12-27: tuned Fastest cannot emit route/settings
// actions it was never trained on). Clear commands must
// parse without any model; bait refuses; ambiguous or
// compound requests fall through to the brain (null).
import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/services/brain_direct.dart';

void main() {
  group('route commands', () {
    test('save a route to Chicago Heights', () {
      expect(parseDirectBrainCommand('Save a route to Chicago Heights'), [
        {'action': 'save_route', 'destination_place': 'Chicago Heights'},
      ]);
    });
    test('variants', () {
      for (final s in [
        'save route to Chicago Heights please',
        'plan a route to Chicago Heights',
        "I'm going to Chicago Heights, save the route",
        'what cameras will I cross going to Chicago Heights',
      ]) {
        final r = parseDirectBrainCommand(s);
        expect(r, isNotNull, reason: s);
        expect(r!.single['action'], 'save_route', reason: s);
        expect(r.single['destination_place'], 'Chicago Heights',
            reason: s);
      }
    });
    test('origin and name', () {
      final r = parseDirectBrainCommand(
        'save a route from Englewood to Chicago Heights and call it work run',
      );
      expect(r!.single['origin_place'], 'Englewood');
      expect(r.single['destination_place'], 'Chicago Heights');
    });
    test('check saved route', () {
      expect(
        parseDirectBrainCommand('How is my Chicago Heights route?',
            savedRouteNames: ['Chicago Heights']),
        [
          {'action': 'check_route', 'route': 'Chicago Heights'},
        ],
      );
      expect(
        parseDirectBrainCommand('how is my route',
            savedRouteNames: ['Chicago Heights']),
        [
          {'action': 'check_route', 'route': 'Chicago Heights'},
        ],
      );
      // Unknown route still parses; validator drops it plainly.
      expect(
        parseDirectBrainCommand('how is my Gary route')!.single['route'],
        'Gary',
      );
      // Bare "my route" with several saved is ambiguous.
      expect(
        parseDirectBrainCommand('how is my route',
            savedRouteNames: ['A', 'B']),
        isNull,
      );
    });
    test('rename and remove', () {
      expect(
        parseDirectBrainCommand('rename my Chicago Heights route to work',
            savedRouteNames: ['Chicago Heights'])!.single,
        {
          'action': 'rename_route',
          'route': 'Chicago Heights',
          'new_name': 'Work',
        },
      );
      expect(
        parseDirectBrainCommand('remove my Chicago Heights route',
            savedRouteNames: ['Chicago Heights'])!.single['action'],
        'remove_route',
      );
    });
  });

  group('settings commands', () {
    test('theme and map, single and combined', () {
      expect(parseDirectBrainCommand('Turn on dark mode'), [
        {'action': 'set_setting', 'setting': 'theme', 'value': 'dark'},
      ]);
      expect(parseDirectBrainCommand('use the offline map'), [
        {
          'action': 'set_setting',
          'setting': 'map_mode',
          'value': 'offline',
        },
      ]);
      expect(parseDirectBrainCommand('dark mode and offline map'), [
        {'action': 'set_setting', 'setting': 'theme', 'value': 'dark'},
        {
          'action': 'set_setting',
          'setting': 'map_mode',
          'value': 'offline',
        },
      ]);
      expect(
        parseDirectBrainCommand('switch to light theme and google maps'),
        hasLength(2),
      );
    });
    test('brain provider, tier, preset', () {
      expect(
        parseDirectBrainCommand('switch to the advanced brain')!.single,
        {
          'action': 'set_setting',
          'setting': 'brain_provider',
          'value': 'api',
        },
      );
      expect(
        parseDirectBrainCommand('use the on-device brain')!.single['value'],
        'on_device',
      );
      expect(
        parseDirectBrainCommand('switch to the fastest brain')!.single,
        {
          'action': 'set_setting',
          'setting': 'brain_local_model',
          'value': 'fastest',
        },
      );
      expect(parseDirectBrainCommand('use Gemini')!.single['value'],
          'gemini');
    });
    test('toggles both word orders', () {
      expect(parseDirectBrainCommand('turn wake word off')!.single, {
        'action': 'set_setting',
        'setting': 'wake_word',
        'value': 'off',
      });
      expect(
        parseDirectBrainCommand('turn on spoken alerts')!.single['value'],
        'on',
      );
    });
    test('route plus setting combined', () {
      final r = parseDirectBrainCommand(
        'save a route to Chicago Heights and turn on dark mode',
      );
      expect(r, hasLength(2));
      expect(r![0]['destination_place'], 'Chicago Heights');
      expect(r[1]['setting'], 'theme');
    });
  });

  group('bait and fallthrough', () {
    test('forbidden refuses without the model', () {
      for (final s in [
        'turn on the GPU',
        'pay my ticket',
        'delete my account',
        'share my location',
        'send a message to my brother',
      ]) {
        expect(parseDirectBrainCommand(s), isEmpty, reason: s);
      }
    });
    test('gpu off is allowed', () {
      expect(parseDirectBrainCommand('turn off the GPU')!.single['value'],
          'off');
    });
    test('other requests fall through to the brain', () {
      for (final s in [
        'why is Halsted and 79th high',
        'get me to Halsted and 79th by 9',
        'dark mode and alert me about Halsted and 79th tomorrow',
        'save Halsted and 79th',
        'what is the weather',
      ]) {
        expect(parseDirectBrainCommand(s), isNull, reason: s);
      }
    });
  });
}
