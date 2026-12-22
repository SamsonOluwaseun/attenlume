import '../ai/conference_writing.dart';
import '../ai/session_material.dart' show estimateTokens;
import '../ai/text_generation_engine.dart';

final class NothingToWriteFromException implements Exception {
  const NothingToWriteFromException();

  @override
  String toString() => 'No session in this conference has a summary yet';
}

final class EmptyWritingException implements Exception {
  const EmptyWritingException();

  @override
  String toString() => 'The model gave an empty answer';
}

/// Writes a [WritingKind] from a conference's saved session summaries with
/// one request (P3-03). Summaries are already grounded in the transcripts
/// (P3-02), so the whole conference fits a small context.
class ConferenceWriter {
  ConferenceWriter({required this.engine, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final TextGenerationEngine engine;
  final DateTime Function() _clock;

  static const _overheadTokens = 64;
  static const _minAnswerTokens = 256;
  static const _minMaterialTokens = 128;

  bool _cancelled = false;

  /// Answer room for [kind] on this engine: the kind's own, but never more
  /// than 45% of the context, so a small context still gets the material.
  int answerTokensFor(WritingKind kind) {
    final cap = (engine.contextTokens * 0.45).floor();
    final answer = kind.answerTokens < cap ? kind.answerTokens : cap;
    return answer < _minAnswerTokens ? _minAnswerTokens : answer;
  }

  /// Throws [NothingToWriteFromException] without sources,
  /// [EmptyWritingException] for an empty answer and
  /// [TextGenerationCancelledException] after [cancel].
  Future<WritingDraft> write(
    WritingKind kind, {
    required String conferenceId,
    required WritingContext context,
    required List<WritingSource> sources,
    void Function(double progress)? onProgress,
  }) async {
    if (sources.isEmpty) throw const NothingToWriteFromException();
    _cancelled = false;
    final answer = answerTokensFor(kind);
    final words = (kind.words * answer / kind.answerTokens).round();
    final system = writingSystemPrompt(kind, words);
    final budget =
        engine.contextTokens -
        estimateTokens(system) -
        estimateTokens(writingPrompt(context, const [])) -
        answer -
        _overheadTokens;
    if (budget < _minMaterialTokens) {
      throw StateError('The model context is too small for writing');
    }
    final fitted = fitWritingSources(sources, budget);
    // Never send a request that cannot fit the model, nor one left with no
    // session content to write from.
    if (fitted.sessionIds.isEmpty ||
        fitted.lines.fold(0, (n, l) => n + estimateTokens(l) + 1) > budget) {
      throw StateError('The model context is too small for writing');
    }
    _checkCancelled();
    final text = await engine.generate(
      TextGenerationRequest(
        system: system,
        prompt: writingPrompt(context, fitted.lines),
        maxOutputTokens: answer,
        temperature: 0.4,
      ),
      onProgress: onProgress == null
          ? null
          : (p) => onProgress(p.clamp(0.0, 0.99)),
    );
    _checkCancelled();
    final cleaned = cleanWritingAnswer(text);
    if (cleaned.isEmpty) throw const EmptyWritingException();
    onProgress?.call(1);
    return WritingDraft(
      conferenceId: conferenceId,
      kind: kind,
      modelId: engine.modelId,
      createdAt: _clock(),
      text: cleaned,
      sourcesFingerprint: writingSourcesFingerprint(sources, context: context),
      sessionIds: fitted.sessionIds,
      sessionsLeftOut: fitted.leftOut,
    );
  }

  /// Stops the current request; [write] then throws
  /// [TextGenerationCancelledException].
  Future<void> cancel() async {
    _cancelled = true;
    await engine.cancel();
  }

  void _checkCancelled() {
    if (_cancelled) throw const TextGenerationCancelledException();
  }
}
