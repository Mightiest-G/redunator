// Deterministic pre-parser tests (Gabriel's phone,
// 2026-12-27: tuned Fastest cannot emit route/settings
// actions it was never trained on). Clear commands must
// parse without any model; bait refuses; ambiguous or
// compound requests fall through to the brain (null).
import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/services/brain_direct.dart';
import 'package:redunator/services/voice_command_parser.dart';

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
        expect(r.single['destination_place'], 'Chicago Heights', reason: s);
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
        parseDirectBrainCommand(
          'How is my Chicago Heights route?',
          savedRouteNames: ['Chicago Heights'],
        ),
        [
          {'action': 'check_route', 'route': 'Chicago Heights'},
        ],
      );
      expect(
        parseDirectBrainCommand(
          'how is my route',
          savedRouteNames: ['Chicago Heights'],
        ),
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
        parseDirectBrainCommand('how is my route', savedRouteNames: ['A', 'B']),
        isNull,
      );
    });
    test('exact Gabriel phrase: how is my West Pullman route', () {
      // 2026-12-27: saving worked, this ask did not.
      for (final saved in <List<String>>[
        ['West Pullman'],
        ['Chicago Heights', 'West Pullman'],
        ['West Pullman, Chicago'],
      ]) {
        final r = parseDirectBrainCommand(
          'how is my West Pullman route',
          savedRouteNames: saved,
        );
        expect(r!.single['action'], 'check_route', reason: '$saved');
        expect(r.single['route'], saved.last, reason: '$saved');
      }
      // Voice parser must not swallow it as a camera query.
      expect(
        parseVoiceCommand('how is my West Pullman route').kind,
        VoiceCommandKind.brainRequest,
      );
      expect(
        parseVoiceCommand('what about my West Pullman route').kind,
        VoiceCommandKind.brainRequest,
      );
      expect(
        parseVoiceCommand('how bad is my West Pullman route').kind,
        VoiceCommandKind.brainRequest,
      );
    });
    test('check phrasings and root mishear', () {
      const saved = ['Chicago Heights', 'West Pullman'];
      for (final s in [
        'how is my West Pullman root',
        "how's my West Pullman route",
        'how s my west pullman route',
        'check my West Pullman route',
        'check the West Pullman root please',
        'what about my West Pullman route',
        'how risky is my West Pullman route',
        'is my West Pullman route safe',
        'route to West Pullman risk',
        'check the route to West Pullman',
        'risk on my West Pullman route',
        'cameras on my West Pullman route',
        'what cameras are on my West Pullman route',
        'any high risk cameras on the route to West Pullman',
        'West Pullman route risk',
        'my West Pullman route',
        'West Pullman',
        'how are the cameras on my West Pullman route today',
        'tell me about my West Pullman route',
      ]) {
        final r = parseDirectBrainCommand(s, savedRouteNames: saved);
        expect(r, isNotNull, reason: s);
        expect(r!.single['action'], 'check_route', reason: s);
        expect(r.single['route'], 'West Pullman', reason: s);
      }
    });
    test('fuzzy saved names', () {
      const saved = ['Chicago Heights', 'West Pullman'];
      for (final s in [
        'how is my west pull man route',
        'how is my wes pullman route',
        'how is my pullman route',
        'how is my chicgo hights route',
        'how is my heights route',
        'how is my chicago route',
      ]) {
        final r = parseDirectBrainCommand(s, savedRouteNames: saved);
        expect(r!.single['action'], 'check_route', reason: s);
      }
      expect(
        parseDirectBrainCommand(
          'how is my west pull man route',
          savedRouteNames: saved,
        )!.single['route'],
        'West Pullman',
      );
    });
    test('one saved route is the default', () {
      for (final s in [
        'how is my route',
        'how is my root',
        'check my route',
        'cameras on my route',
        'route risk',
        'how is my West Pullman route',
      ]) {
        expect(
          parseDirectBrainCommand(
            s,
            savedRouteNames: ['Chicago Heights'],
          )!.single['route'],
          'Chicago Heights',
          reason: s,
        );
      }
    });
    test('several saved: bare/ambiguous/unknown asks which', () {
      const saved = ['Chicago Heights', 'West Pullman', 'Work'];
      for (final s in [
        'how is my route',
        'how is my root',
        'check my route',
        'cameras on my route',
        'how is my Gary route',
      ]) {
        expect(
          parseDirectBrainCommand(s, savedRouteNames: saved),
          isNull,
          reason: s,
        );
        final choice = parseDirectRouteChoice(s, savedRouteNames: saved);
        expect(choice!.options, saved, reason: s);
      }
      // Fuzzy matching two routes lists just those two.
      final choice = parseDirectRouteChoice(
        'how is my heights route',
        savedRouteNames: ['Chicago Heights', 'Gary Heights', 'Work'],
      );
      expect(choice!.options, ['Chicago Heights', 'Gary Heights']);
      // Unique match is not a choice.
      expect(
        parseDirectRouteChoice(
          'how is my West Pullman route',
          savedRouteNames: saved,
        ),
        isNull,
      );
    });
    test('choice answer by number or name', () {
      const options = ['Chicago Heights', 'West Pullman'];
      expect(matchRouteChoiceAnswer('two', options), 'West Pullman');
      expect(matchRouteChoiceAnswer('the second one', options), 'West Pullman');
      expect(matchRouteChoiceAnswer('1', options), 'Chicago Heights');
      expect(matchRouteChoiceAnswer('West Pullman', options), 'West Pullman');
      expect(
        matchRouteChoiceAnswer('west pull man route', options),
        'West Pullman',
      );
      expect(matchRouteChoiceAnswer('yes', options), isNull);
      expect(matchRouteChoiceAnswer('banana', options), isNull);
    });
    test('rename and remove', () {
      expect(
        parseDirectBrainCommand(
          'rename my Chicago Heights route to work',
          savedRouteNames: ['Chicago Heights'],
        )!.single,
        {
          'action': 'rename_route',
          'route': 'Chicago Heights',
          'new_name': 'Work',
        },
      );
      expect(
        parseDirectBrainCommand(
          'remove my Chicago Heights route',
          savedRouteNames: ['Chicago Heights'],
        )!.single['action'],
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
        {'action': 'set_setting', 'setting': 'map_mode', 'value': 'offline'},
      ]);
      expect(parseDirectBrainCommand('dark mode and offline map'), [
        {'action': 'set_setting', 'setting': 'theme', 'value': 'dark'},
        {'action': 'set_setting', 'setting': 'map_mode', 'value': 'offline'},
      ]);
      expect(
        parseDirectBrainCommand('switch to light theme and google maps'),
        hasLength(2),
      );
    });
    test('brain provider, tier, preset', () {
      expect(parseDirectBrainCommand('switch to the advanced brain')!.single, {
        'action': 'set_setting',
        'setting': 'brain_provider',
        'value': 'api',
      });
      expect(
        parseDirectBrainCommand('use the on-device brain')!.single['value'],
        'on_device',
      );
      expect(parseDirectBrainCommand('switch to the fastest brain')!.single, {
        'action': 'set_setting',
        'setting': 'brain_local_model',
        'value': 'fastest',
      });
      expect(parseDirectBrainCommand('use Gemini')!.single['value'], 'gemini');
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

  group('safer route phrases', () {
    test('destination forms parse to save preview', () {
      for (final phrase in [
        'safer route to Chicago Heights',
        'is there a safer root to Chicago Heights',
        'find a safer route to Chicago Heights',
        'recommend a safer route for Chicago Heights',
      ]) {
        final r = parseDirectBrainCommand(phrase);
        expect(r!.single['action'], 'save_route', reason: phrase);
        expect(
          r.single['destination_place'],
          'Chicago Heights',
          reason: phrase,
        );
      }
    });
    test('saved-name and bare forms parse to check', () {
      expect(
        parseDirectBrainCommand(
          'safer route for my West Pullman route',
          savedRouteNames: ['West Pullman', 'Chicago Heights'],
        )!.single,
        {'action': 'check_route', 'route': 'West Pullman'},
      );
      expect(
        parseDirectBrainCommand(
          'any safer root',
          savedRouteNames: ['West Pullman'],
        )!.single['route'],
        'West Pullman',
      );
      // Several saved + bare: choice list, never a guess.
      expect(
        parseDirectRouteChoice(
          'is there a safer route',
          savedRouteNames: ['West Pullman', 'Chicago Heights'],
        )!.options,
        ['West Pullman', 'Chicago Heights'],
      );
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
      expect(
        parseDirectBrainCommand('turn off the GPU')!.single['value'],
        'off',
      );
    });
    test('other requests fall through to the brain', () {
      for (final s in [
        'why is Halsted and 79th high',
        'get me to Halsted and 79th by 9',
        'dark mode and alert me about Halsted and 79th tomorrow',
        'save Halsted and 79th',
        'what is the weather like in Detroit tomorrow',
      ]) {
        expect(parseDirectBrainCommand(s), isNull, reason: s);
      }
    });
  });
}
