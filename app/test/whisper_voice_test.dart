import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:redunator/services/voice_hearing.dart';
import 'package:redunator/services/whisper_voice_engine.dart';

void main() {
  group('WhisperEndpoint', () {
    test('speech then 900ms quiet endpoints', () {
      final e = WhisperEndpoint();
      expect(e.feed(0.001, 100), isFalse); // ambient
      expect(e.feed(0.05, 100), isFalse); // speech
      expect(e.heardSpeech, isTrue);
      for (var i = 0; i < 8; i++) {
        expect(e.feed(0.001, 100), isFalse);
      }
      expect(e.feed(0.001, 100), isTrue); // 900ms quiet
    });

    test('no speech times out at 6s', () {
      final e = WhisperEndpoint();
      var stopped = false;
      for (var i = 0; i < 60; i++) {
        stopped = e.feed(0.001, 100);
      }
      expect(stopped, isTrue);
      expect(e.heardSpeech, isFalse);
    });

    test('loud ambient does not count as speech forever', () {
      final e = WhisperEndpoint();
      // Constant loud noise: first chunk may trip speech, but
      // max duration still caps capture at 12s.
      var stopped = false;
      for (var i = 0; i < 120 && !stopped; i++) {
        stopped = e.feed(0.05, 100);
      }
      expect(stopped, isTrue);
    });
  });

  test('pcm16Rms silence and tone', () {
    expect(pcm16Rms(Uint8List(3200)), 0);
    final tone = Uint8List(3200);
    for (var i = 0; i < tone.length; i += 2) {
      tone[i] = 0x00;
      tone[i + 1] = 0x40; // 16384 = 0.5
    }
    expect(pcm16Rms(tone), closeTo(0.5, 0.01));
  });

  test('calibration log tags engine arm for A/B', () {
    final log = VoiceCalibrationLog();
    log.record(
      kind: 'conditions',
      confidence: 0.9,
      ambient: VoiceNoiseProfile.car,
      outcome: VoiceHearingOutcome.acted,
    );
    log.record(
      kind: 'conditions',
      confidence: null,
      ambient: VoiceNoiseProfile.car,
      outcome: VoiceHearingOutcome.acted,
      engine: 'whisper',
    );
    final counts = log.summaryCounts();
    expect(counts.keys.any((k) => k.startsWith('android|conditions')), isTrue);
    expect(counts.keys.any((k) => k.startsWith('whisper|conditions')), isTrue);
    // Round-trip keeps engine; old JSON without it = android.
    final restored = VoiceCalibrationEntry.fromJson(log.entries.last.toJson());
    expect(restored.engine, 'whisper');
    final old = VoiceCalibrationEntry.fromJson({
      'kind': 'conditions',
      'bucket': 'high',
      'ambient': 'car',
      'outcome': 'acted',
      'day': 1,
    });
    expect(old.engine, 'android');
  });
}
