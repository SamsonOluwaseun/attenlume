import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/ai/summary_store.dart';
import '../../data/filesystem/app_data_directory.dart';
import '../../data/repositories/repository_providers.dart';
import '../../data/transcription/transcript_store.dart';
import '../../domain/ai/summary_prompt.dart';
import '../../domain/ai/text_generation_engine.dart';
import '../../domain/transcription/transcript.dart';
import '../../platform/ai/language_model_store.dart';
import '../../platform/ai/llama_text_generation_engine.dart';
import '../ai/language_model_providers.dart';
import '../capture/recording_providers.dart';

/// Where summaries get their model (P3-01, P3-02b). Opening the Summary tab only
/// asks [unavailableReason]; the model is loaded when a summary starts.
abstract interface class SummaryModelAccess {
  /// Null when a summary can be made now, otherwise a sentence for the user.
  Future<String?> unavailableReason();

  /// Loads the model. The caller disposes the engine.
  Future<TextGenerationEngine> open();
}

/// Fallback or test stub representing an unavailable summary model.
class NoSummaryModel implements SummaryModelAccess {
  const NoSummaryModel();

  @override
  Future<String?> unavailableReason() async =>
      'Summaries need the on-device AI model, which is not in this version '
      'of Attenlume yet.';

  @override
  Future<TextGenerationEngine> open() =>
      throw StateError('No summary model on this device');
}

/// Real on-device language model access backed by [LanguageModelStore] and
/// [LlamaTextGenerationEngine] (P3-02b, FR-AI-02).
class OnDeviceSummaryModelAccess implements SummaryModelAccess {
  OnDeviceSummaryModelAccess({
    required this.getStore,
    required this.getDescriptor,
    bool? isIos,
    this.inferenceRunner,
    this.cancelRunner,
    this.contextLengthResolver,
    this.totalMemory,
  }) : isIos = isIos ?? Platform.isIOS;

  final Future<LanguageModelStore> Function() getStore;
  final Future<LanguageModelDescriptor> Function() getDescriptor;
  final bool isIos;
  final LlamaInferenceRunner? inferenceRunner;
  final LlamaCancelRunner? cancelRunner;
  final LlamaContextLengthResolver? contextLengthResolver;

  /// The device's total memory, which sizes the context (P3-13); null or a
  /// failed read keeps the safe default.
  final Future<int?> Function()? totalMemory;

  /// Models fully checksummed since this access was created; each model is
  /// verified before its own first load, also after switching (P3-11).
  final _verified = <String>{};

  @override
  Future<String?> unavailableReason() async {
    if (isIos) {
      return 'On-device AI is not supported on iOS for now.';
    }
    final store = await getStore();
    final descriptor = await getDescriptor();
    final path = await store.installedPath(descriptor);
    if (path == null) {
      return 'Download the AI model in Settings > Optional AI';
    }
    return null;
  }

  @override
  Future<TextGenerationEngine> open() async {
    if (isIos) {
      throw UnsupportedError('On-device AI is not supported on iOS for now.');
    }
    final store = await getStore();
    final descriptor = await getDescriptor();

    String? path;
    if (!_verified.contains(descriptor.id)) {
      path = await store.verifyInstalledPath(descriptor);
      if (path != null) {
        _verified.add(descriptor.id);
      }
    } else {
      path = await store.installedPath(descriptor);
    }

    if (path == null) {
      _verified.remove(descriptor.id);
      throw StateError('Download the AI model in Settings > Optional AI');
    }

    int? memory;
    try {
      memory = await totalMemory?.call();
    } on Object {
      memory = null;
    }
    return LlamaTextGenerationEngine(
      modelPath: path,
      maxContextTokens: LlamaTextGenerationEngine.contextTokensForMemory(
        memory,
      ),
      inferenceRunner: inferenceRunner,
      cancelRunner: cancelRunner,
      contextLengthResolver: contextLengthResolver,
    );
  }
}

final summaryModelAccessProvider = Provider<SummaryModelAccess>(
  (ref) => OnDeviceSummaryModelAccess(
    getStore: () => ref.read(languageModelStoreProvider.future),
    getDescriptor: () => ref.read(activeLanguageModelDescriptorProvider.future),
    totalMemory: () => ref.read(deviceMemoryProbeProvider).totalBytes(),
  ),
);

/// Counts instruction tokens for the editor (P3-12): with the installed
/// model's own tokenizer, or the cautious estimate when there is none.
final instructionTokenCounterProvider = Provider<Future<int> Function(String)>(
  (ref) => (text) async {
    try {
      final path = await ref.read(installedLanguageModelPathProvider.future);
      if (path != null) {
        return await LlamaTextGenerationEngine.countTokensIn(path, text);
      }
    } on Object {
      // Fall back to the estimate below.
    }
    return instructionTokenEstimate(text);
  },
);

/// The default instructions for the active model: compact for a small model,
/// otherwise the full adviser brief (P3-12). The editor shows this one.
final effectiveDefaultInstructionsProvider = FutureProvider<String>((
  ref,
) async {
  try {
    final model = await ref.watch(activeLanguageModelDescriptorProvider.future);
    return model.compactPrompt
        ? compactSummaryInstructions
        : defaultSummaryInstructions;
  } on Object {
    return defaultSummaryInstructions;
  }
});

/// The instructions for the next summary (P3-12): the user's own, else the
/// compact default for a small model, else null for the full default.
final summaryInstructionsProvider = Provider<Future<String?> Function()>(
  (ref) => () async {
    final saved = await ref
        .read(settingsRepositoryProvider)
        .summaryInstructions();
    if (saved != null) return saved;
    final model = await ref.read(activeLanguageModelDescriptorProvider.future);
    return model.compactPrompt ? compactSummaryInstructions : null;
  },
);

final summaryStoreProvider = Provider<Future<SummaryStore> Function()>(
  (ref) =>
      () async => SummaryStore(await appDataDirectory()),
);

/// Saved transcripts of one session, as the transcription screen keeps them.
final summaryTranscriptsProvider =
    Provider<Future<List<TranscriptDocument>> Function(String activityId)>(
      (ref) =>
          (activityId) async =>
              TranscriptStore(await appDataDirectory())
                  .listDocuments(activityId: activityId),
    );

/// Looks up the saved transcripts of the given sessions (one conference's)
/// with one scan, made on the first lookup, that opens only their folders
/// (Codex review rounds 42 and 43). Each call gives a fresh index, so one
/// screen load sees one snapshot.
final summaryTranscriptIndexProvider =
    Provider<
      Future<List<TranscriptDocument>> Function(String activityId) Function(
        Set<String> activityIds,
      )
    >(
      (ref) =>
          (activityIds) => transcriptIndex(
            () async =>
                TranscriptStore(await appDataDirectory())
                    .listDocuments(activityIds: activityIds),
          ),
    );

/// A lookup by activity over [listAll], which is called at most once.
Future<List<TranscriptDocument>> Function(String activityId) transcriptIndex(
  Future<List<TranscriptDocument>> Function() listAll,
) {
  Future<Map<String, List<TranscriptDocument>>>? byActivity;
  return (activityId) async {
    final index = await (byActivity ??= () async {
      final grouped = <String, List<TranscriptDocument>>{};
      for (final document in await listAll()) {
        (grouped[document.activityId] ??= []).add(document);
      }
      return grouped;
    }());
    return index[activityId] ?? const [];
  };
}

/// True while a recording holds the recorder: a summary would compete with
/// it for the processor, so it waits (as transcription does, FR-TRN-03).
final summaryBlockedByRecordingProvider = Provider<bool Function()>(
  (ref) =>
      () => ref.read(recordingServiceProvider).status.state.holdsActivity,
);
