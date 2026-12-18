import 'dart:io';

import 'package:attenlume/data/ai/summary_store.dart';
import 'package:attenlume/data/transcription/transcript_store.dart';
import 'package:attenlume/domain/ai/session_summary.dart';
import 'package:attenlume/domain/transcription/transcript.dart';
import 'package:attenlume/features/storage_manager/storage_manager_providers.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../domain/transcription/transcript_test.dart' show sampleDocument;

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('text_cleanup_test');
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  TranscriptDocument transcriptOf(String id) => TranscriptDocument.fromJson({
    ...sampleDocument().toJson(),
    'activityId': id,
  });

  SessionSummary summaryOf(String id) => SessionSummary(
    activityId: id,
    modelId: 'test-model',
    createdAt: DateTime.utc(2026, 12, 18),
    materialFingerprint: 'f',
    summary: 'Samlytics Conference 2026 keynote.',
    points: const [],
  );

  test('P1-61 FR-CONF-08 removes transcripts and summaries of the listed '
      'sessions and reports the ones that failed', () async {
    for (final id in ['s-1', 's-2', 's-3']) {
      await TranscriptStore(root).saveOriginal(transcriptOf(id));
      await SummaryStore(root).save(summaryOf(id));
    }
    // s-2's transcript folder is replaced by a file: refused, not followed.
    Directory('${root.path}/transcripts-v1/s-2').deleteSync(recursive: true);
    File('${root.path}/transcripts-v1/s-2').writeAsStringSync('x');

    final cleanup = ActivityTextCleanup(() async => root);
    final failed = await cleanup.remove(['s-1', 's-2']);

    expect(failed, {'s-2'});
    expect(
      await TranscriptStore(root).listDocuments(activityId: 's-1'),
      isEmpty,
    );
    expect(await SummaryStore(root).load('s-1'), isNull);
    expect(await SummaryStore(root).load('s-2'), isNull);
    expect(
      await TranscriptStore(root).listDocuments(activityId: 's-3'),
      hasLength(1),
    );
    expect(await SummaryStore(root).load('s-3'), isNotNull);

    await cleanup.allowSaves(['s-1']);
    await TranscriptStore(root).saveOriginal(transcriptOf('s-1'));
    await SummaryStore(root).save(summaryOf('s-1'));
  });
}
