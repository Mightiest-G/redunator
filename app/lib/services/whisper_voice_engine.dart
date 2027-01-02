// Optional Whisper base.en command listening (Exclusive A/B,
// Gabriel 2027-01-02 "Try it").
//
// Shape: Android's recognizer keeps wake-word duty ("hey
// Freda" loop, permission, biasing); Whisper only transcribes
// the command stage when the Settings toggle is on AND the
// model is downloaded. Toggle off or model missing = Android
// exactly as before. Same parser, same repeat-back rules
// downstream; Whisper reports no confidence, so repeat-back
// (confidence-gated) does not fire on Whisper transcripts —
// state-changing commands still get their plan confirmation.
//
// Honest costs: model download 148 MB (ggml base.en f16,
// SHA-256 verified by whisper_ggml), kept loaded in native
// memory between commands (faster repeat, ~150 MB RAM),
// transcription answers after speech ends (no streaming
// final), phone latency unmeasured until Gabriel's A/B.
// Audio is captured to memory only, never stored or sent.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:record/record.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

import 'voice_command_service.dart';
import 'voice_hearing.dart';

/// Vocabulary prompt from the offline eval
/// (tools/whisper_eval): base+prompt parsed 88% synthetic vs
/// 73% without. Vocabulary, not test sentences.
const String kWhisperVocabPrompt =
    'Freda, camera, conditions, route, weekdays, flashing, '
    'nearest camera, safer route, watch my route, report this '
    'camera, risk, safest time to leave, digest, stop, yes, no, '
    'State, Cicero, Chicago Heights, West Pullman.';

const int kWhisperModelBytes = 147964211; // ggml-base.en.bin

/// Model download/state for Settings. Download is explicit
/// (148 MB); nothing downloads on toggle alone.
class WhisperModelManager {
  WhisperModelManager({WhisperController? controller})
    : _controller = controller ?? WhisperController();

  final WhisperController _controller;

  Future<bool> isDownloaded() async {
    try {
      final path = await _controller.getPath(WhisperModel.baseEn);
      final f = File(path);
      return await f.exists() && await f.length() == kWhisperModelBytes;
    } catch (_) {
      return false;
    }
  }

  /// Downloads + SHA-256 verifies (whisper_ggml). Throws on
  /// failure, leaving no partial model behind.
  Future<void> download() => _controller.downloadModel(WhisperModel.baseEn);

  Future<void> delete() async {
    await _controller.releaseModel();
    final path = await _controller.getPath(WhisperModel.baseEn);
    final f = File(path);
    if (await f.exists()) await f.delete();
  }
}

/// Endpoint decision for one PCM chunk, pure for tests.
/// Speech when RMS beats max(2.5x noise floor, floor);
/// endpoint after [silenceMs] of quiet following speech.
class WhisperEndpoint {
  WhisperEndpoint({
    this.silenceMs = 900,
    this.maxMs = 12000,
    this.noSpeechMs = 6000,
  });

  final int silenceMs;
  final int maxMs;
  final int noSpeechMs;
  double _noiseFloor = 0.002;
  bool heardSpeech = false;
  int _elapsedMs = 0;
  int _quietMs = 0;
  double ambientRmsDb = -60;

  /// Feed chunk RMS (0..1) + duration; true = stop capture.
  bool feed(double rms, int chunkMs) {
    _elapsedMs += chunkMs;
    if (!heardSpeech) {
      ambientRmsDb = 20 * (math.log(math.max(rms, 1e-6)) / math.ln10);
      if (rms > math.max(2.5 * _noiseFloor, 0.008)) {
        heardSpeech = true;
        _quietMs = 0;
      } else {
        _noiseFloor = 0.9 * _noiseFloor + 0.1 * rms;
      }
    } else if (rms > math.max(2.0 * _noiseFloor, 0.006)) {
      _quietMs = 0;
    } else {
      _quietMs += chunkMs;
      if (_quietMs >= silenceMs) return true;
    }
    if (!heardSpeech && _elapsedMs >= noSpeechMs) return true;
    return _elapsedMs >= maxMs;
  }
}

double pcm16Rms(Uint8List bytes) {
  if (bytes.length < 2) return 0;
  var sum = 0.0;
  final n = bytes.length ~/ 2;
  for (var i = 0; i < n; i++) {
    final v = bytes[i * 2] | (bytes[i * 2 + 1] << 8);
    final s = v >= 32768 ? v - 65536 : v;
    sum += (s / 32768) * (s / 32768);
  }
  return math.sqrt(sum / n);
}

/// Hybrid engine: platform wake/permission/biasing/speaking,
/// Whisper command stage when enabled + model present.
class HybridVoiceInputEngine
    implements VoiceInputEngine, VoiceBiasingPhraseSink, VoiceSpeakingSink {
  HybridVoiceInputEngine({
    required this._platform,
    required this._whisperEnabled,
    WhisperModelManager? models,
    WhisperController? controller,
    AudioRecorder? recorder,
  }) : _models = models ?? WhisperModelManager(controller: controller),
       _controller = controller ?? WhisperController(),
       _recorder = recorder ?? AudioRecorder();

  final PlatformVoiceInputEngine _platform;
  final bool Function() _whisperEnabled;
  final WhisperModelManager _models;
  final WhisperController _controller;
  final AudioRecorder _recorder;
  final StreamController<VoiceInputEvent> _own =
      StreamController<VoiceInputEvent>.broadcast();
  bool _capturing = false;
  bool _stopRequested = false;
  DateTime? _captureStart;

  @override
  Stream<VoiceInputEvent> get events =>
      StreamGroup.merge([_platform.events, _own.stream]);

  @override
  Future<bool> isAvailable() => _platform.isAvailable();

  @override
  Future<bool> requestPermission() => _platform.requestPermission();

  @override
  Future<bool> startWake() => _platform.startWake();

  @override
  Future<void> stopWake() => _platform.stopWake();

  @override
  Future<void> setSpeaking(bool speaking) => _platform.setSpeaking(speaking);

  @override
  Future<void> setBiasingPhrases(
    List<String> phrases, {
    String? noiseProfile,
  }) => _platform.setBiasingPhrases(phrases, noiseProfile: noiseProfile);

  @override
  Future<void> stopCommand() async {
    _stopRequested = true;
    await _platform.stopCommand();
    if (_capturing) {
      try {
        await _recorder.stop();
      } catch (_) {}
    }
  }

  @override
  Future<bool> startCommand() async {
    if (!_whisperEnabled() || !await _models.isDownloaded()) {
      return _platform.startCommand();
    }
    if (_capturing) return false;
    _capturing = true;
    _stopRequested = false;
    unawaited(_runWhisper());
    return true;
  }

  Future<void> _runWhisper() async {
    final endpoint = WhisperEndpoint();
    StreamSubscription<Uint8List>? audioSub;
    try {
      if (!await _recorder.hasPermission()) {
        _own.add(
          const VoiceInputError(
            'whisper_permission',
            'Microphone permission is off.',
          ),
        );
        return;
      }
      final pcm = await _recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 16000,
          numChannels: 1,
          echoCancel: true,
          noiseSuppress: true,
          autoGain: true,
        ),
      );
      _captureStart = DateTime.now();
      _own.add(const VoiceListeningChanged(true));
      final gated = StreamController<Uint8List>();
      var done = false;
      audioSub = pcm.listen(
        (chunk) {
          if (done) return;
          gated.add(chunk);
          final ms = chunk.length * 1000 ~/ 32000;
          if (_stopRequested || endpoint.feed(pcm16Rms(chunk), ms)) {
            done = true;
            unawaited(gated.close());
            unawaited(_recorder.stop());
          }
        },
        onError: (_) {
          if (!done) {
            done = true;
            unawaited(gated.close());
          }
        },
        onDone: () {
          if (!done) {
            done = true;
            unawaited(gated.close());
          }
        },
      );
      final session = await _controller.transcribeLive(
        model: WhisperModel.baseEn,
        pcm16Stream: gated.stream,
        lang: 'en',
        initialPrompt: kWhisperVocabPrompt,
        suppressNonSpeechTokens: true,
        keepModelLoaded: true,
      );
      final partialSub = session.partials.listen((text) {
        _own.add(VoicePartial(text));
        final word = text.trim().toLowerCase().replaceAll(
          RegExp(r'[^a-z ]'),
          '',
        );
        if (word == 'stop' || word == 'yes' || word == 'no') {
          _own.add(
            VoiceBarge(
              word,
              category: word,
              isExact: true,
              elapsedMs: _captureStart == null
                  ? null
                  : DateTime.now().difference(_captureStart!).inMilliseconds,
            ),
          );
        }
      });
      final text = (await session.stop()).trim();
      await partialSub.cancel();
      _own.add(const VoiceListeningChanged(false));
      if (_stopRequested) return;
      if (!endpoint.heardSpeech || text.isEmpty) {
        _own.add(
          const VoiceInputError(
            'whisper_no_speech',
            'I did not hear anything. Try again closer to the phone.',
          ),
        );
        return;
      }
      _own.add(
        VoiceFinal(
          text,
          ambientRmsDb: endpoint.ambientRmsDb,
          engine: 'whisper',
        ),
      );
    } catch (e) {
      _own.add(const VoiceListeningChanged(false));
      if (!_stopRequested) {
        _own.add(
          VoiceInputError(
            'whisper_failed',
            'Whisper listening failed. Android listening still works '
            'if you turn Whisper off in Settings.',
          ),
        );
      }
    } finally {
      await audioSub?.cancel();
      _capturing = false;
    }
  }
}

// Minimal merge (avoid async package dependency).
class StreamGroup {
  static Stream<T> merge<T>(List<Stream<T>> streams) {
    late StreamController<T> out;
    final subs = <StreamSubscription<T>>[];
    out = StreamController<T>.broadcast(
      onListen: () {
        for (final s in streams) {
          subs.add(s.listen(out.add, onError: out.addError));
        }
      },
      onCancel: () async {
        for (final s in subs) {
          await s.cancel();
        }
        subs.clear();
      },
    );
    return out.stream;
  }
}
