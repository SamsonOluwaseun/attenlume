import 'dart:convert';

import '../ai/conference_writing.dart';
import '../ai/session_material.dart' show estimateTokens;
import '../ai/text_generation_engine.dart';

/// A recording started before the model began writing; nothing was asked
/// of it (Codex review round 45).
final class WritingBlockedByRecordingException implements Exception {
  const WritingBlockedByRecordingException();

  @override
  String toString() => 'A recording is running';
}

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
  ConferenceWriter({
    required this.engine,
    DateTime Function()? clock,
    this.blocked,
  }) : _clock = clock ?? DateTime.now;

  final TextGenerationEngine engine;

  /// True while a recording holds the processor. Checked right before the
  /// model is asked, after the prompt has been fitted, which can take a
  /// while (as the Summary tab does).
  final bool Function()? blocked;
  final DateTime Function() _clock;

  static const _overheadTokens = 64;
  static const _minAnswerTokens = 256;
  static const _minMaterialTokens = 128;

  /// After a refit for dense text the estimated budget may fall well below
  /// [_minMaterialTokens] while the real count still fits.
  static const _minRefitTokens = 16;

  bool _cancelled = false;

  /// Answer room for [kind] on this engine: the kind's own, but never more
  /// than 45% of the context, so a small context still gets the material.
  int answerTokensFor(WritingKind kind) {
    final cap = (engine.contextTokens * 0.45).floor();
    final answer = kind.answerTokens < cap ? kind.answerTokens : cap;
    return answer < _minAnswerTokens ? _minAnswerTokens : answer;
  }

  /// Throws [NothingToWriteFromException] without sources [kind] may use,
  /// [EmptyWritingException] for an empty answer and
  /// [TextGenerationCancelledException] after [cancel].
  Future<WritingDraft> write(
    WritingKind kind, {
    required String conferenceId,
    required WritingContext context,
    required List<WritingSource> sources,
    void Function(double progress)? onProgress,
  }) async {
    // The public kinds never use private material, whoever calls this:
    // private sessions and summaries that hold, or may hold, private
    // thoughts are dropped here too (Codex review round 40).
    sources = kind.allowsPrivate
        ? sources
        : [
            for (final s in sources)
              if (!s.isPrivate && !s.summary.mayHavePrivateNotes) s,
          ];
    if (sources.isEmpty) throw const NothingToWriteFromException();
    _cancelled = false;
    final answer = answerTokensFor(kind);
    final words = (kind.words * answer / kind.answerTokens).round();
    final system = writingSystemPrompt(kind, words);
    // The conference details are bounded first, so long goals cannot leave
    // the session notes no room (Codex review round 25).
    // Measured with the tokenizer too: dense goals (Chinese, Japanese) cost
    // more than the estimate, so their share is shrunk in proportion until
    // they fit it (Codex review round 27).
    final share = (engine.contextTokens * 0.2).floor();
    var allowance = share;
    var bounded = fitWritingContext(context, allowance);
    for (var attempt = 0; attempt < 4 && bounded.goals.isNotEmpty; attempt++) {
      final goalsPrompt = writingPrompt(bounded, const []);
      // Without the tokenizer, the byte bound the request is checked with
      // sizes the goals too (Codex review round 63).
      final real = await _countOne(goalsPrompt) ?? _cautiousTokens(goalsPrompt);
      _checkCancelled();
      if (real <= share) break;
      final estimated = estimateTokens(writingPrompt(bounded, const []));
      allowance = (estimated * share / real * 0.9).floor();
      bounded = fitWritingContext(context, allowance);
    }
    var budget =
        engine.contextTokens -
        estimateTokens(system) -
        estimateTokens(writingPrompt(bounded, const [])) -
        answer -
        _overheadTokens;
    ({List<String> lines, List<String> sessionIds, int leftOut})? fitted;
    String? prompt;
    // The fit uses a cautious estimate; the model's own tokenizer then
    // checks the whole request, and the notes are refitted tighter while
    // dense text (other scripts, numbers) runs over (Codex review round 25).
    if (budget < _minMaterialTokens) {
      throw StateError('The model context is too small for writing');
    }
    for (var attempt = 0; attempt < 6; attempt++) {
      if (budget < _minRefitTokens) break;
      final candidate = fitWritingSources(sources, budget);
      // Never send a request that cannot fit the model, nor one left with
      // no session content to write from.
      if (candidate.sessionIds.isEmpty ||
          candidate.lines.fold(0, (n, l) => n + estimateTokens(l) + 1) >
              budget) {
        break;
      }
      final text = writingPrompt(bounded, candidate.lines);
      final counts = await _count(system, text);
      _checkCancelled();
      // Without the tokenizer, a cautious bound stands in for the count, so
      // dense text still fits (Codex review round 51).
      final room =
          engine.contextTokens -
          answer -
          _overheadTokens -
          (counts?.system ?? _cautiousTokens(system));
      final used = counts?.prompt ?? _cautiousTokens(text);
      if (used <= room) {
        fitted = candidate;
        prompt = text;
        break;
      }
      if (room <= 0) break;
      // Shrink in proportion to the measured density, with a margin, so
      // text counted at several times the estimate (Chinese, Japanese)
      // still gets a smaller selection rather than none (Codex review
      // round 26).
      final scaled = (budget * room / used * 0.9).floor();
      budget = scaled < budget ? scaled : budget - 1;
    }
    if (fitted == null || prompt == null) {
      throw StateError('The model context is too small for writing');
    }
    _checkCancelled();
    if (blocked?.call() ?? false) {
      throw const WritingBlockedByRecordingException();
    }
    final text = await engine.generate(
      TextGenerationRequest(
        system: system,
        prompt: prompt,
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
      privateSessionIds: [
        for (final s in sources)
          // Its own record, whatever the caller marked (round 41).
          if ((s.isPrivate || s.summary.mayHavePrivateNotes) &&
              fitted.sessionIds.contains(s.activityId))
            s.activityId,
      ],
      materialFingerprints: {
        for (final s in sources)
          if (fitted.sessionIds.contains(s.activityId))
            s.activityId: s.summary.materialFingerprint,
      },
    );
  }

  /// [text] counted with the model's tokenizer, or null if counting fails.
  Future<int?> _countOne(String text) async {
    try {
      return await engine.countTokens(text);
    } on TextGenerationCancelledException {
      rethrow;
    } on Object {
      return null;
    }
  }

  /// [system] and [prompt] counted with the model's tokenizer, or null if
  /// counting fails, when the cautious estimate the fit used stands.
  /// An upper bound on any byte-level tokenizer's count: never more than a
  /// token per UTF-8 byte, even with byte fallback (Codex review round 52).
  /// A request that cannot fit under it is declined, not guessed.
  static int _cautiousTokens(String text) => utf8.encode(text).length;

  Future<({int system, int prompt})?> _count(
    String system,
    String prompt,
  ) async {
    try {
      return (
        system: await engine.countTokens(system),
        prompt: await engine.countTokens(prompt),
      );
    } on TextGenerationCancelledException {
      rethrow;
    } on Object {
      return null;
    }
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
