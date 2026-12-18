import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:attenlume/domain/transcription/transcription_engine.dart';
import 'package:attenlume/platform/transcription/audio_to_wav_converter.dart';
import 'package:attenlume/platform/transcription/transcription_exceptions.dart';
import 'package:attenlume/platform/transcription/whisper_cpu.dart';
import 'package:attenlume/platform/transcription/whisper_transcription_engine.dart';
import 'package:audio_decoder/audio_decoder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_whisper_ggml/flutter_whisper.dart';

class _FakeAudioConverter implements AudioToWavConverter {
  bool wasCalled = false;
  String? lastInputPath;
  String? lastOutputPath;

  @override
  Future<String> convertToWav({
    required String inputPath,
    required String outputPath,
    int sampleRate = 16000,
    int channels = 1,
    int bitDepth = 16,
  }) async {
    wasCalled = true;
    lastInputPath = inputPath;
    lastOutputPath = outputPath;
    final file = File(outputPath);
    final bytes = Uint8List(44 + 32000);
    final view = ByteData.sublistView(bytes);
    bytes.setRange(0, 4, 'RIFF'.codeUnits);
    view.setUint32(4, bytes.length - 8, Endian.little);
    bytes.setRange(8, 12, 'WAVE'.codeUnits);
    bytes.setRange(12, 16, 'fmt '.codeUnits);
    view.setUint32(16, 16, Endian.little);
    view.setUint16(20, 1, Endian.little);
    view.setUint16(22, 1, Endian.little);
    view.setUint32(24, 16000, Endian.little);
    view.setUint32(28, 32000, Endian.little);
    view.setUint16(32, 2, Endian.little);
    view.setUint16(34, 16, Endian.little);
    bytes.setRange(36, 40, 'data'.codeUnits);
    view.setUint32(40, 32000, Endian.little);
    file.writeAsBytesSync(
      bytes,
    ); // One second of generated silence, no voice sample.
    return outputPath;
  }
}

class _FakeWhisperBackend implements WhisperBackend {
  bool wasTranscribeCalled = false;
  WhisperTranscribeConfig? lastConfig;

  /// Samples given to each call, in order.
  final calls = <int>[];
  bool wasCancelCalled = false;
  bool wasDisposeCalled = false;
  Completer<WhisperResult>? pendingTranscribe;

  @override
  Future<WhisperResult> transcribe(
    Float32List samples,
    WhisperTranscribeConfig config, {
    void Function(int progress)? onProgress,
    void Function(WhisperSegment segment)? onSegment,
  }) async {
    wasTranscribeCalled = true;
    lastConfig = config;
    calls.add(samples.length);
    onProgress?.call(25);
    onProgress?.call(75);

    if (pendingTranscribe != null) {
      return pendingTranscribe!.future;
    }

    const segments = [
      WhisperSegment(
        text: 'Hello world',
        start: Duration(seconds: 0),
        end: Duration(seconds: 2),
      ),
      WhisperSegment(
        text: 'Testing transcription',
        start: Duration(seconds: 2),
        end: Duration(seconds: 5),
      ),
    ];
    for (final s in segments) {
      onSegment?.call(s);
    }
    return const WhisperResult(
      language: 'en',
      segments: segments,
      vadSegments: [],
      timings: WhisperTimings(
        sample: Duration.zero,
        encode: Duration.zero,
        decode: Duration.zero,
        batchDecode: Duration.zero,
        prompt: Duration.zero,
      ),
    );
  }

  @override
  void cancel() {
    wasCancelCalled = true;
    if (pendingTranscribe != null && !pendingTranscribe!.isCompleted) {
      pendingTranscribe!.completeError(const TranscriptionCancelledException());
    }
  }

  @override
  void dispose() {
    wasDisposeCalled = true;
  }
}

void main() {
  _longRecordingTests();

  late Directory tempDir;
  late File sourceAudioFile;
  late File modelFile;
  late _FakeAudioConverter audioConverter;
  late _FakeWhisperBackend whisperBackend;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('engine_test_');
    sourceAudioFile = File(
      '${tempDir.path}${Platform.pathSeparator}recording.m4a',
    );
    sourceAudioFile.writeAsStringSync('dummy-audio-content');

    modelFile = File('${tempDir.path}${Platform.pathSeparator}ggml-test.bin');
    modelFile.writeAsStringSync('dummy-model-weights');

    audioConverter = _FakeAudioConverter();
    whisperBackend = _FakeWhisperBackend();
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  WhisperTranscriptionEngine createEngine({
    Duration audioDuration = const Duration(seconds: 30),
  }) {
    return WhisperTranscriptionEngine(
      audioConverter: audioConverter,
      audioInfoProvider: (path) async => AudioInfo(
        duration: audioDuration,
        sampleRate: 44100,
        channels: 1,
        bitRate: 64000,
        format: 'm4a',
      ),
      whisperLoader: (path) async => FlutterWhisper.withBackend(whisperBackend),
    );
  }

  group('WhisperTranscriptionEngine', () {
    test(
      'P3-01c FR-TRN-10 unsupported CPU never decodes or loads Whisper',
      () async {
        final engine = WhisperTranscriptionEngine(
          cpu: PlatformWhisperCpu(
            isWindows: true,
            featurePresent: (_) => false,
          ),
          audioConverter: audioConverter,
          audioInfoProvider: (_) async => throw StateError('must not decode'),
          whisperLoader: (_) async => throw StateError('must not load'),
        );
        await expectLater(
          engine.transcribe(
            audioPath: sourceAudioFile.path,
            modelDirectory: modelFile.path,
            onProgress: (_) {},
          ),
          throwsA(isA<UnsupportedWhisperCpuException>()),
        );
        expect(audioConverter.wasCalled, isFalse);
        expect(sourceAudioFile.readAsStringSync(), 'dummy-audio-content');
        await engine.dispose();
      },
    );

    test(
      'P3-01c FR-TRN-10 supported CPU permits model load and transcription',
      () async {
        var loaded = false;
        final engine = WhisperTranscriptionEngine(
          cpu: PlatformWhisperCpu(isWindows: true, featurePresent: (_) => true),
          audioConverter: audioConverter,
          audioInfoProvider: (_) async => const AudioInfo(
            duration: Duration(seconds: 1),
            sampleRate: 16000,
            channels: 1,
            bitRate: 256000,
            format: 'wav',
          ),
          whisperLoader: (_) async {
            loaded = true;
            return FlutterWhisper.withBackend(whisperBackend);
          },
        );
        final spans = await engine.transcribe(
          audioPath: sourceAudioFile.path,
          modelDirectory: modelFile.path,
          onProgress: (_) {},
        );
        expect(loaded, isTrue);
        expect(whisperBackend.wasTranscribeCalled, isTrue);
        expect(spans.first.text, 'Hello world');
        await engine.dispose();
      },
    );
    test('P2-11 FR-TRN-10 a segment straddling a skipped pause moves to the '
        'speech that holds most of it', () {
      Duration s(num seconds) =>
          Duration(milliseconds: (seconds * 1000).round());
      // The second "Welcome" came back as 25.84-49.97 s on Windows; the
      // regions model speech at 15-26.3 s and 46.3-57.6 s plus padding.
      final regions = [
        WhisperVadSegment(start: s(14.7), end: s(26.6)),
        WhisperVadSegment(start: s(46.0), end: s(57.6)),
      ];
      final aligned = alignToSpeech([
        WhisperSegment(text: 'Welcome.', start: s(14.84), end: s(18.84)),
        WhisperSegment(text: 'Welcome again.', start: s(25.84), end: s(49.97)),
        WhisperSegment(text: 'Tail.', start: s(55), end: s(70)),
      ], regions);
      expect(aligned[0].start, s(14.84));
      expect(aligned[0].end, s(18.84));
      expect(aligned[1].start, s(46.0));
      expect(aligned[1].end, s(49.97));
      expect(aligned[1].text, 'Welcome again.');
      // A segment within one region is never moved.
      expect(aligned[2].start, s(55));
      expect(aligned[2].end, s(70));
      // Continuous speech split into back-to-back regions is one speech
      // run: a segment across the join keeps its full span.
      final adjacent = alignToSpeech(
        [WhisperSegment(text: 'Join.', start: s(28), end: s(32))],
        [
          WhisperVadSegment(start: s(30), end: s(60)),
          WhisperVadSegment(start: s(0), end: s(30.2)),
        ],
      );
      expect(adjacent.single.start, s(28));
      expect(adjacent.single.end, s(32));
      // Equal overlap either side of a real pause: the later speech wins.
      final tie = alignToSpeech(
        [WhisperSegment(text: 'Tie.', start: s(8), end: s(22))],
        [
          WhisperVadSegment(start: s(0), end: s(10)),
          WhisperVadSegment(start: s(20), end: s(30)),
        ],
      );
      expect(tie.single.start, s(20));
      expect(tie.single.end, s(22));
      // Without VAD regions, or with one, nothing changes.
      final plain = [WhisperSegment(text: 'x', start: s(1), end: s(30))];
      expect(alignToSpeech(plain, const []), same(plain));
      expect(alignToSpeech(plain, [regions.first]), same(plain));
    });

    test('P2-11 FR-TRN-10 without a silence model every sample is '
        'transcribed', () async {
      final engine = createEngine();
      await engine.transcribe(
        audioPath: sourceAudioFile.path,
        modelDirectory: modelFile.path,
        onProgress: (_) {},
      );
      expect(whisperBackend.lastConfig?.vad, isNull);
      await engine.dispose();
    });

    test('P2-11 FR-TRN-10 an installed silence model turns on conservative '
        'silence skipping', () async {
      for (final path in ['models/ggml-silero-v6.2.0.bin', null]) {
        final backend = _FakeWhisperBackend();
        final engine = WhisperTranscriptionEngine(
          audioConverter: audioConverter,
          audioInfoProvider: (_) async => const AudioInfo(
            duration: Duration(seconds: 30),
            sampleRate: 16000,
            channels: 1,
            bitRate: 256000,
            format: 'wav',
          ),
          whisperLoader: (_) async => FlutterWhisper.withBackend(backend),
          vadModelPath: () async => path,
        );
        await engine.transcribe(
          audioPath: sourceAudioFile.path,
          modelDirectory: modelFile.path,
          onProgress: (_) {},
        );
        final vad = backend.lastConfig?.vad;
        if (path == null) {
          expect(vad, isNull);
        } else {
          expect(vad?.modelPath, path);
          // Never shorter pauses than a second; padding keeps word edges.
          expect(vad?.minimumSilenceDuration, const Duration(seconds: 1));
          expect(vad?.speechPadding, const Duration(milliseconds: 300));
          expect(vad?.threshold, 0.5);
        }
        expect(backend.lastConfig?.language, 'en');
        await engine.dispose();
      }
    });

    test(
      'transcribe successfully produces segment-relative TranscriptSpans',
      () async {
        final engine = createEngine();
        final progressList = <double>[];

        final spans = await engine.transcribe(
          audioPath: sourceAudioFile.path,
          modelDirectory: modelFile.path,
          onProgress: progressList.add,
        );

        expect(audioConverter.wasCalled, isTrue);
        expect(whisperBackend.wasTranscribeCalled, isTrue);
        // Upstream auto mode currently requests language detection only.
        expect(whisperBackend.lastConfig?.language, 'en');
        expect(
          whisperBackend.lastConfig?.threads,
          whisperThreads(Platform.numberOfProcessors),
        );
        expect(spans.length, 2);
        expect(spans[0].text, 'Hello world');
        expect(spans[0].start, const Duration(seconds: 0));
        expect(spans[0].end, const Duration(seconds: 2));

        expect(spans[1].text, 'Testing transcription');
        expect(spans[1].start, const Duration(seconds: 2));
        expect(spans[1].end, const Duration(seconds: 5));

        // Progress verified clamped in [0.0, 1.0]
        expect(progressList, isNotEmpty);
        expect(progressList.first, equals(0.0));
        expect(progressList.last, equals(1.0));
        for (final p in progressList) {
          expect(p >= 0.0 && p <= 1.0, isTrue);
        }

        // Source audio file was preserved
        expect(sourceAudioFile.existsSync(), isTrue);
      },
    );

    test(
      'throws AudioDecodingException when source audio does not exist',
      () async {
        final engine = createEngine();
        expect(
          () => engine.transcribe(
            audioPath: '${tempDir.path}/nonexistent.m4a',
            modelDirectory: modelFile.path,
            onProgress: (_) {},
          ),
          throwsA(isA<AudioDecodingException>()),
        );
      },
    );

    test(
      'throws WhisperModelNotFoundException when no model file is in directory',
      () async {
        final engine = createEngine();
        final emptyModelDir = Directory('${tempDir.path}/empty_models')
          ..createSync();

        expect(
          () => engine.transcribe(
            audioPath: sourceAudioFile.path,
            modelDirectory: emptyModelDir.path,
            onProgress: (_) {},
          ),
          throwsA(isA<WhisperModelNotFoundException>()),
        );
      },
    );

    test(
      'P2-15 FR-TRN-03 audio over 4 hours is refused before conversion',
      () async {
        final engine = createEngine(
          audioDuration: kMaxTranscriptionDuration + const Duration(seconds: 1),
        );

        expect(
          () => engine.transcribe(
            audioPath: sourceAudioFile.path,
            modelDirectory: modelFile.path,
            onProgress: (_) {},
          ),
          throwsA(
            isA<AudioDecodingException>().having(
              (e) => e.message,
              'message',
              contains('4 hours'),
            ),
          ),
        );
        // Ensure conversion was never even started
        expect(audioConverter.wasCalled, isFalse);
      },
    );

    test('disallows concurrent transcription jobs', () async {
      final engine = createEngine();
      whisperBackend.pendingTranscribe = Completer<WhisperResult>();

      final firstJob = engine.transcribe(
        audioPath: sourceAudioFile.path,
        modelDirectory: modelFile.path,
        onProgress: (_) {},
      );

      // Second transcribe while first is in flight
      expect(
        () => engine.transcribe(
          audioPath: sourceAudioFile.path,
          modelDirectory: modelFile.path,
          onProgress: (_) {},
        ),
        throwsA(isA<StateError>()),
      );

      // Clean up first job
      whisperBackend.pendingTranscribe!.complete(
        const WhisperResult(
          language: 'en',
          segments: [],
          vadSegments: [],
          timings: WhisperTimings(
            sample: Duration.zero,
            encode: Duration.zero,
            decode: Duration.zero,
            batchDecode: Duration.zero,
            prompt: Duration.zero,
          ),
        ),
      );
      await firstJob;
    });

    test(
      'cancellation throws TranscriptionCancelledException and stops backend',
      () async {
        final engine = createEngine();
        whisperBackend.pendingTranscribe = Completer<WhisperResult>();

        final job = engine.transcribe(
          audioPath: sourceAudioFile.path,
          modelDirectory: modelFile.path,
          onProgress: (_) {},
        );

        while (!whisperBackend.wasTranscribeCalled) {
          await Future<void>.delayed(Duration.zero);
        }
        final expected = expectLater(
          job,
          throwsA(isA<TranscriptionCancelledException>()),
        );
        await engine.cancel();
        await expected;
        expect(whisperBackend.wasCancelCalled, isTrue);
        expect(whisperBackend.wasDisposeCalled, isTrue);

        // Multiple cancels are idempotent
        await engine.cancel();
      },
    );

    test(
      'dispose cancels active work, cleans up resources and is idempotent',
      () async {
        final engine = createEngine();
        await engine.dispose();
        // Multiple disposes are idempotent
        await engine.dispose();

        expect(
          () => engine.transcribe(
            audioPath: sourceAudioFile.path,
            modelDirectory: modelFile.path,
            onProgress: (_) {},
          ),
          throwsA(isA<StateError>()),
        );
      },
    );
  });
  test('FR-TRN-04 metadata failure and nonpositive duration fail closed before conversion', () async {
    for (final duration in [Duration.zero, const Duration(seconds: -1)]) {
      final engine = createEngine(audioDuration: duration);
      await expectLater(
        engine.transcribe(
          audioPath: sourceAudioFile.path,
          modelDirectory: modelFile.path,
          onProgress: (_) {},
        ),
        throwsA(isA<AudioDecodingException>()),
      );
      expect(audioConverter.wasCalled, isFalse);
      await engine.dispose();
    }
    final engine = WhisperTranscriptionEngine(
      audioConverter: audioConverter,
      audioInfoProvider: (_) async => throw StateError('metadata unavailable'),
    );
    await expectLater(
      engine.transcribe(
        audioPath: sourceAudioFile.path,
        modelDirectory: modelFile.path,
        onProgress: (_) {},
      ),
      throwsA(isA<AudioDecodingException>()),
    );
    expect(audioConverter.wasCalled, isFalse);
    await engine.dispose();
  });

  test(
    'FR-TRN-06 metadata wait is reserved and cancellation cannot be reset',
    () async {
      final info = Completer<AudioInfo>();
      final engine = WhisperTranscriptionEngine(
        audioConverter: audioConverter,
        audioInfoProvider: (_) => info.future,
      );
      final job = engine.transcribe(
        audioPath: sourceAudioFile.path,
        modelDirectory: modelFile.path,
        onProgress: (_) {},
      );
      expect(
        () => engine.transcribe(
          audioPath: sourceAudioFile.path,
          modelDirectory: modelFile.path,
          onProgress: (_) {},
        ),
        throwsStateError,
      );
      final expected = expectLater(
        job,
        throwsA(isA<TranscriptionCancelledException>()),
      );
      final cancelled = engine.cancel();
      info.complete(
        const AudioInfo(
          duration: Duration(seconds: 1),
          sampleRate: 16000,
          channels: 1,
          bitRate: 256000,
          format: 'wav',
        ),
      );
      await cancelled;
      await expected;
      expect(audioConverter.wasCalled, isFalse);
      await engine.dispose();
    },
  );

  test(
    'FR-TRN-06 dispose drains a late native load and releases its session',
    () async {
      final loaded = Completer<FlutterWhisper>();
      final entered = Completer<void>();
      final engine = WhisperTranscriptionEngine(
        audioConverter: audioConverter,
        audioInfoProvider: (_) async => const AudioInfo(
          duration: Duration(seconds: 1),
          sampleRate: 16000,
          channels: 1,
          bitRate: 256000,
          format: 'wav',
        ),
        whisperLoader: (_) {
          entered.complete();
          return loaded.future;
        },
      );
      final job = engine.transcribe(
        audioPath: sourceAudioFile.path,
        modelDirectory: modelFile.path,
        onProgress: (_) {},
      );
      final expected = expectLater(
        job,
        throwsA(isA<TranscriptionCancelledException>()),
      );
      await entered.future;
      var completed = false;
      final disposed = engine.dispose().then((_) => completed = true);
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      loaded.complete(FlutterWhisper.withBackend(whisperBackend));
      await disposed;
      await expected;
      expect(whisperBackend.wasDisposeCalled, isTrue);
      expect(whisperBackend.wasTranscribeCalled, isFalse);
      await engine.dispose();
    },
  );

  test('P2-15 FR-TRN-03 a 25 minute recording reaches Whisper in full, one '
      'model load, with later windows shifted to their place', () async {
    var loads = 0;
    final engine = WhisperTranscriptionEngine(
      audioConverter: _LongConverter(25 * 60, quiet: [(9 * 60 + 50, 0.5)]),
      audioInfoProvider: (_) async => const AudioInfo(
        duration: Duration(minutes: 25),
        sampleRate: 16000,
        channels: 1,
        bitRate: 48000,
        format: 'm4a',
      ),
      whisperLoader: (_) async {
        loads++;
        return FlutterWhisper.withBackend(whisperBackend);
      },
      threads: 6,
    );
    final progress = <double>[];
    final spans = await engine.transcribe(
      audioPath: sourceAudioFile.path,
      modelDirectory: modelFile.path,
      onProgress: progress.add,
    );

    expect(loads, 1);
    expect(whisperBackend.lastConfig!.threads, 6);
    expect(whisperBackend.calls.length, greaterThan(1));
    expect(
      whisperBackend.calls.fold<int>(0, (a, b) => a + b),
      25 * 60 * 16000,
      reason: 'every sample is transcribed exactly once',
    );
    // The fake hears two phrases per window; the later windows' phrases sit
    // at their real place in the recording.
    expect(spans.length, 2 * whisperBackend.calls.length);
    final secondWindow = whisperBackend.calls.first / 16000;
    expect(spans[2].start.inMilliseconds / 1000, closeTo(secondWindow, 0.001));
    expect(spans.last.start, greaterThan(const Duration(minutes: 19)));
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
    }
    expect(progress.last, 1);
    await engine.dispose();
  });

  test(
    'FR-TRN-04 oversized converted WAV is refused before backend allocation',
    () async {
      final engine = WhisperTranscriptionEngine(
        audioConverter: _OversizedConverter(),
        audioInfoProvider: (_) async => const AudioInfo(
          duration: Duration(seconds: 1),
          sampleRate: 16000,
          channels: 1,
          bitRate: 256000,
          format: 'wav',
        ),
        whisperLoader: (_) async {
          fail('No native model allocation for oversized output');
        },
      );
      await expectLater(
        engine.transcribe(
          audioPath: sourceAudioFile.path,
          modelDirectory: modelFile.path,
          onProgress: (_) {},
        ),
        throwsA(isA<AudioDecodingException>()),
      );
      expect(sourceAudioFile.readAsStringSync(), 'dummy-audio-content');
      await engine.dispose();
    },
  );
}

/// Writes a mono 16 kHz WAV of [seconds]: steady noise, with near silence
/// for the stretches in [quiet] (start second, length in seconds).
class _LongConverter implements AudioToWavConverter {
  _LongConverter(this.seconds, {this.quiet = const []});

  final double seconds;
  final List<(double, double)> quiet;

  @override
  Future<String> convertToWav({
    required String inputPath,
    required String outputPath,
    int sampleRate = 16000,
    int channels = 1,
    int bitDepth = 16,
  }) async {
    File(outputPath).writeAsBytesSync(wavOf(seconds, quiet: quiet));
    return outputPath;
  }
}

Int16List _pcm(double seconds, {List<(double, double)> quiet = const []}) {
  final samples = Int16List((seconds * 16000).round());
  for (var i = 0; i < samples.length; i++) {
    final t = i / 16000;
    final silent = quiet.any((q) => t >= q.$1 && t < q.$1 + q.$2);
    samples[i] = silent ? 0 : (i.isEven ? 3000 : -3000);
  }
  return samples;
}

Uint8List wavOf(double seconds, {List<(double, double)> quiet = const []}) {
  final pcm = _pcm(seconds, quiet: quiet);
  final data = pcm.buffer.asUint8List();
  final bytes = Uint8List(44 + data.length);
  final view = ByteData.sublistView(bytes);
  bytes.setRange(0, 4, 'RIFF'.codeUnits);
  view.setUint32(4, bytes.length - 8, Endian.little);
  bytes.setRange(8, 12, 'WAVE'.codeUnits);
  bytes.setRange(12, 16, 'fmt '.codeUnits);
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little);
  view.setUint16(22, 1, Endian.little);
  view.setUint32(24, 16000, Endian.little);
  view.setUint32(28, 32000, Endian.little);
  view.setUint16(32, 2, Endian.little);
  view.setUint16(34, 16, Endian.little);
  bytes.setRange(36, 40, 'data'.codeUnits);
  view.setUint32(40, data.length, Endian.little);
  bytes.setRange(44, bytes.length, data);
  return bytes;
}

void _longRecordingTests() {
  group('P2-15 FR-TRN-03 long recordings are transcribed in full', () {
    Int16List Function(int, int) reader(Int16List pcm) =>
        (start, count) => Int16List.sublistView(pcm, start, start + count);

    test('a segment rolled at 10 minutes and a moment stays one window', () {
      const total = (10 * 60 + 0.4) * 16000;
      expect(planWindows(total.round(), (_, _) => fail('no cut needed')), [
        (0, total.round()),
      ]);
      // Up to a minute over still goes in one window.
      expect(planWindows(11 * 60 * 16000, (_, _) => fail('no cut')).length, 1);
    });

    test('40 minutes is cut at quiet moments into windows of at most '
        '11 minutes that cover every sample', () {
      // Pauses a little before each ten-minute mark.
      final pcm = _pcm(
        40 * 60,
        quiet: [(9 * 60 + 45, 0.5), (19 * 60 + 40, 0.5), (29 * 60 + 50, 0.5)],
      );
      final windows = planWindows(pcm.length, reader(pcm));

      expect(windows.length, 4);
      expect(windows.first.$1, 0);
      expect(windows.last.$2, pcm.length);
      for (var i = 1; i < windows.length; i++) {
        expect(windows[i].$1, windows[i - 1].$2, reason: 'no gap or overlap');
      }
      for (final (start, end) in windows) {
        expect(end - start, lessThanOrEqualTo(11 * 60 * 16000));
      }
      // Each cut falls inside its pause.
      final cuts = [for (final w in windows.skip(1)) w.$1 / 16000];
      expect(cuts[0], inInclusiveRange(9 * 60 + 45, 9 * 60 + 45.5));
      expect(cuts[1], inInclusiveRange(19 * 60 + 40, 19 * 60 + 40.5));
    });

    test('a window read that ends early is refused, never a silent hole '
        '(Codex round 4)', () {
      final dir = Directory.systemTemp.createTempSync('attenlume_pcm_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/short.pcm')
        ..writeAsBytesSync(List.filled(1000, 1));
      final handle = file.openSync();
      addTearDown(handle.closeSync);

      expect(readPcm(handle, 0, 0, 500), hasLength(500));
      expect(
        () => readPcm(handle, 0, 0, 501),
        throwsA(isA<AudioDecodingException>()),
      );
    });

    test('threads follow the processor: half the cores, 2 to 8', () {
      expect(whisperThreads(1), 2);
      expect(whisperThreads(8), 4);
      expect(whisperThreads(12), 6);
      expect(whisperThreads(32), 8);
    });
  });
}

class _OversizedConverter implements AudioToWavConverter {
  @override
  Future<String> convertToWav({
    required String inputPath,
    required String outputPath,
    int sampleRate = 16000,
    int channels = 1,
    int bitDepth = 16,
  }) async {
    final handle = File(outputPath).openSync(mode: FileMode.write);
    handle.truncateSync(maxWavBytesFor(const Duration(seconds: 1)) + 1);
    handle.closeSync();
    return outputPath;
  }
}
