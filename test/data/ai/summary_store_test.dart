import 'dart:io';

import 'package:attenlume/data/ai/summary_store.dart';
import 'package:attenlume/domain/ai/session_summary.dart';
import 'package:flutter_test/flutter_test.dart';

SessionSummary _summary(String activityId) => SessionSummary(
  activityId: activityId,
  modelId: 'test-model',
  createdAt: DateTime.utc(2026, 12, 18),
  materialFingerprint: 'f',
  summary: 'Samlytics Conference 2026 opening talk.',
  points: const [],
);

void main() {
  late Directory root;
  late SummaryStore store;

  setUp(() {
    root = Directory.systemTemp.createTempSync('summary_store_test');
    store = SummaryStore(root);
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  test('P1-61 FR-CONF-08 deleting a session removes its summary', () async {
    await store.save(_summary('activity-1'));
    await store.save(_summary('activity-2'));

    await store.delete('activity-1');

    expect(await store.load('activity-1'), isNull);
    expect(await store.load('activity-2'), isNotNull);
    // Nothing saved is not an error.
    await store.delete('activity-3');
  });

  test('P1-61 a summary finished after its session was deleted is not saved '
      '(Codex round 6)', () async {
    await store.delete('activity-1');

    await expectLater(
      store.save(_summary('activity-1')),
      throwsA(isA<StateError>()),
    );
    expect(await SummaryStore(root).load('activity-1'), isNull);
  });

  test('P1-61 delete refuses a file in place of the summaries folder, as '
      'save does (Codex round 6)', () async {
    File('${root.path}/summaries-v1').writeAsStringSync('not a folder');
    await expectLater(
      store.delete('activity-1'),
      throwsA(isA<FileSystemException>()),
    );
    expect(File('${root.path}/summaries-v1').existsSync(), isTrue);
  });

  test('P1-61 delete does not follow a linked summaries folder '
      '(Codex round 6)', () async {
    final outside = Directory('${root.path}/outside')..createSync();
    final target = File('${outside.path}/activity-1.json')
      ..writeAsStringSync('{}');
    try {
      Link('${root.path}/summaries-v1').createSync(outside.path);
    } on FileSystemException {
      markTestSkipped('This system does not allow links here');
      return;
    }
    await expectLater(
      store.delete('activity-1'),
      throwsA(isA<FileSystemException>()),
    );
    expect(target.existsSync(), isTrue);
  });
}
