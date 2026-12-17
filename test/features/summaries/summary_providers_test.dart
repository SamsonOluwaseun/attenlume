import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:attenlume/app/theme/app_theme.dart';
import 'package:attenlume/data/ai/summary_store.dart';
import 'package:attenlume/domain/transcription/transcript.dart';
import 'package:attenlume/features/summaries/summary_providers.dart';
import 'package:attenlume/features/summaries/summary_section.dart';
import 'package:attenlume/platform/ai/language_model_store.dart';
import 'package:attenlume/platform/ai/llama_text_generation_engine.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

TranscriptDocument _testTranscript() => TranscriptDocument(
  activityId: 'a1',
  segmentId: 's1',
  createdAt: DateTime.utc(2026, 11, 5),
  machineSpans: [
    TranscriptSpan(
      start: Duration.zero,
      end: const Duration(seconds: 10),
      text: 'Welcome to Samlytics Conference 2026.',
    ),
    TranscriptSpan(
      start: const Duration(seconds: 20),
      end: const Duration(seconds: 30),
      text: 'Samlytics Data Services provides on-device AI capabilities.',
    ),
  ],
);

void main() {
  late Directory tempDir;
  late LanguageModelStore modelStore;
  late SummaryStore summaryStore;
  late LanguageModelDescriptor testDescriptor;

  const fakeModelContent = 'dummy gguf model bytes 12345678';
  final fakeModelBytes = utf8.encode(fakeModelContent);
  final fakeModelSha256 = sha256.convert(fakeModelBytes).toString();

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('p3_02b_test_');
    modelStore = LanguageModelStore(baseDirectory: tempDir);
    summaryStore = SummaryStore(tempDir);
    testDescriptor = LanguageModelDescriptor(
      id: 'test_model',
      name: 'Test Gemma Model',
      sizeBytes: fakeModelBytes.length,
      sha256: fakeModelSha256,
      downloadUrl: 'https://example.com/test_model.gguf',
      fileName: 'test_model.gguf',
      licence: 'Apache 2.0',
      deviceNotice: 'Runs locally',
    );
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  void installFakeModel() {
    final modelFile = File(
      '${tempDir.path}${Platform.pathSeparator}${testDescriptor.fileName}',
    );
    modelFile.writeAsBytesSync(fakeModelBytes, flush: true);
    final markerFile = File('${modelFile.path}.sha256');
    markerFile.writeAsStringSync(testDescriptor.sha256, flush: true);
  }

  group('P3-02b [FR-AI-02] OnDeviceSummaryModelAccess unit tests', () {
    test('P3-02b [FR-AI-02] unavailableReason returns download guidance when no model installed', () async {
      final access = OnDeviceSummaryModelAccess(
        getStore: () async => modelStore,
        getDescriptor: () async => testDescriptor,
        isIos: false,
      );

      final reason = await access.unavailableReason();
      expect(reason, 'Download the AI model in Settings > Optional AI');
    });

    test('P3-02b [FR-AI-02] unavailableReason returns unsupported message when on iOS', () async {
      installFakeModel();
      final access = OnDeviceSummaryModelAccess(
        getStore: () async => modelStore,
        getDescriptor: () async => testDescriptor,
        isIos: true,
      );

      final reason = await access.unavailableReason();
      expect(reason, 'On-device AI is not supported on iOS for now.');
    });

    test('P3-02b [FR-AI-02] unavailableReason returns null when model installed and verified', () async {
      installFakeModel();
      final access = OnDeviceSummaryModelAccess(
        getStore: () async => modelStore,
        getDescriptor: () async => testDescriptor,
        isIos: false,
      );

      final reason = await access.unavailableReason();
      expect(reason, isNull);
    });

    test('P3-02b [FR-AI-02] open verifies model on first load and returns LlamaTextGenerationEngine', () async {
      installFakeModel();
      final access = OnDeviceSummaryModelAccess(
        getStore: () async => modelStore,
        getDescriptor: () async => testDescriptor,
        isIos: false,
        inferenceRunner: (req, cb) async => 1,
        contextLengthResolver: (p) => 2048,
      );

      final engine = await access.open();
      expect(engine, isA<LlamaTextGenerationEngine>());
      expect(
        (engine as LlamaTextGenerationEngine).modelPath,
        contains('test_model.gguf'),
      );
      await engine.dispose();
    });

    test('P3-13 [FR-AI-02] context is sized by device memory; unknown or '
        'a failed read keeps 2,048', () async {
      const gib = 1024 * 1024 * 1024;
      expect(LlamaTextGenerationEngine.contextTokensForMemory(null), 2048);
      expect(LlamaTextGenerationEngine.contextTokensForMemory(4 * gib), 2048);
      expect(
        LlamaTextGenerationEngine.contextTokensForMemory(5 * gib + gib ~/ 2),
        4096,
      );
      expect(LlamaTextGenerationEngine.contextTokensForMemory(11 * gib), 8192);

      installFakeModel();
      Future<int> contextFor(Future<int?> Function() memory) async {
        final access = OnDeviceSummaryModelAccess(
          getStore: () async => modelStore,
          getDescriptor: () async => testDescriptor,
          isIos: false,
          inferenceRunner: (req, cb) async => 1,
          // The model itself was trained for far more.
          contextLengthResolver: (p) => 131072,
          totalMemory: memory,
        );
        final engine = await access.open();
        final tokens = engine.contextTokens;
        await engine.dispose();
        return tokens;
      }

      expect(await contextFor(() async => 8 * gib), 4096);
      expect(await contextFor(() async => 16 * gib), 8192);
      expect(await contextFor(() async => null), 2048);
      expect(await contextFor(() => Future.error(StateError('probe'))), 2048);
    });

    test(
      'P3-11 switching models fully verifies the second model too',
      () async {
        installFakeModel();
        // A second model whose file has the right size and marker but
        // corrupted bytes: only a full checksum can catch it.
        final other = LanguageModelDescriptor(
          id: 'other_model',
          name: 'Other',
          sizeBytes: fakeModelBytes.length,
          sha256: fakeModelSha256,
          downloadUrl: 'https://example.com/other_model.gguf',
          fileName: 'other_model.gguf',
          licence: 'Gemma Terms of Use',
          deviceNotice: 'Runs locally',
        );
        final corrupt = File(
          '${tempDir.path}${Platform.pathSeparator}${other.fileName}',
        );
        corrupt.writeAsBytesSync(
          List.filled(fakeModelBytes.length, 0x41),
          flush: true,
        );
        File('${corrupt.path}.sha256').writeAsStringSync(other.sha256);

        var active = testDescriptor;
        final access = OnDeviceSummaryModelAccess(
          getStore: () async => modelStore,
          getDescriptor: () async => active,
          isIos: false,
          inferenceRunner: (req, cb) async => 1,
          contextLengthResolver: (p) => 2048,
        );
        final first = await access.open();
        await first.dispose();

        active = other;
        await expectLater(access.open(), throwsStateError);
        expect(corrupt.existsSync(), isFalse);
      },
    );

    test(
      'P3-02b [FR-AI-02] open treats full verification failure as no model',
      () async {
        // Write mismatched/corrupt file with marker
        final modelFile = File(
          '${tempDir.path}${Platform.pathSeparator}${testDescriptor.fileName}',
        );
        modelFile.writeAsBytesSync(
          utf8.encode('tampered bytes 1234'),
          flush: true,
        );
        final markerFile = File('${modelFile.path}.sha256');
        markerFile.writeAsStringSync(testDescriptor.sha256, flush: true);

        final access = OnDeviceSummaryModelAccess(
          getStore: () async => modelStore,
          getDescriptor: () async => testDescriptor,
          isIos: false,
          inferenceRunner: (req, cb) async => 1,
        );

        expect(
          access.open,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'Download the AI model in Settings > Optional AI',
            ),
          ),
        );

        // Verification failure removed the file, so unavailableReason now guides to Settings
        final reason = await access.unavailableReason();
        expect(reason, 'Download the AI model in Settings > Optional AI');
      },
    );

    test('P3-02b [FR-AI-02] open throws UnsupportedError on iOS', () async {
      installFakeModel();
      final access = OnDeviceSummaryModelAccess(
        getStore: () async => modelStore,
        getDescriptor: () async => testDescriptor,
        isIos: true,
        inferenceRunner: (req, cb) async => 1,
      );

      expect(
        access.open,
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            'On-device AI is not supported on iOS for now.',
          ),
        ),
      );
    });
  });

  group('P3-02b [FR-AI-02] SummarySection widget tests', () {
    Future<void> pumpSection(
      WidgetTester tester, {
      required SummaryModelAccess modelAccess,
      bool recording = false,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            summaryTranscriptsProvider.overrideWithValue(
              (_) async => [_testTranscript()],
            ),
            summaryStoreProvider.overrideWithValue(() async => summaryStore),
            summaryModelAccessProvider.overrideWithValue(modelAccess),
            summaryInstructionsProvider.overrideWithValue(() async => null),
            summaryBlockedByRecordingProvider.overrideWithValue(
              () => recording,
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: SummarySection(
                  activityId: 'a1',
                  title: 'Samlytics Conference 2026 Session',
                  notesMd: null,
                  bookmarks: const [],
                  cuts: const [],
                  canPlay: true,
                  onPlayFrom: (_) {},
                  onOpenTranscription: () async {},
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
    }

    testWidgets(
      'P3-02b [FR-AI-02] widget shows download guidance when no model installed',
      (tester) async {
        final access = OnDeviceSummaryModelAccess(
          getStore: () async => modelStore,
          getDescriptor: () async => testDescriptor,
          isIos: false,
        );

        await pumpSection(tester, modelAccess: access);

        expect(
          find.text('Download the AI model in Settings > Optional AI'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('summary-create')), findsNothing);
      },
    );

    testWidgets('P3-02b [FR-AI-02] widget shows unsupported message on iOS', (
      tester,
    ) async {
      installFakeModel();
      final access = OnDeviceSummaryModelAccess(
        getStore: () async => modelStore,
        getDescriptor: () async => testDescriptor,
        isIos: true,
      );

      await pumpSection(tester, modelAccess: access);

      expect(
        find.text('On-device AI is not supported on iOS for now.'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('summary-create')), findsNothing);
    });

    testWidgets(
      'P3-02b [FR-AI-02] widget shows Create summary and generates with installed model',
      (tester) async {
        installFakeModel();
        final access = OnDeviceSummaryModelAccess(
          getStore: () async => modelStore,
          getDescriptor: () async => testDescriptor,
          isIos: false,
          inferenceRunner: (req, cb) async {
            scheduleMicrotask(() {
              cb(
                'SUMMARY: Grounded summary of Samlytics Conference 2026.\n'
                    'POINT [00:05]: Key note on local processing.\n'
                    'FOLLOWUP [00:25]: Explore offline models.\n'
                    'QUESTION: How are models deployed?',
                '',
                true,
                null,
              );
            });
            return 1;
          },
          contextLengthResolver: (p) => 2048,
        );

        await pumpSection(tester, modelAccess: access);

        final createButton = find.byKey(const Key('summary-create'));
        expect(createButton, findsOneWidget);

        await tester.tap(createButton);
        await settle(tester);

        expect(
          find.text('Grounded summary of Samlytics Conference 2026.'),
          findsOneWidget,
        );
        expect(find.text('Key note on local processing.'), findsOneWidget);
      },
    );

    testWidgets(
      'P3-02b [FR-AI-02] widget blocks start when recording is active',
      (tester) async {
        installFakeModel();
        final access = OnDeviceSummaryModelAccess(
          getStore: () async => modelStore,
          getDescriptor: () async => testDescriptor,
          isIos: false,
          inferenceRunner: (req, cb) async => 1,
          contextLengthResolver: (p) => 2048,
        );

        await pumpSection(tester, modelAccess: access, recording: true);

        final createButton = find.byKey(const Key('summary-create'));
        expect(createButton, findsOneWidget);

        await tester.tap(createButton);
        await tester.pump();

        expect(
          find.text(
            'A recording is running. Summaries wait until it stops, so the '
            'recording keeps the processor.',
          ),
          findsOneWidget,
        );
      },
    );
  });
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 25; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}
