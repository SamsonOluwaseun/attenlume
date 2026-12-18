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

  test('P1-61 delete also removes a copy left by a save cut short '
      '(Codex round 10)', () async {
    await store.save(_summary('activity-2'));
    final folder = '${root.path}/summaries-v1';
    final left = File('$folder/activity-1.json.tmp-123-4')
      ..writeAsStringSync('{"summary":"private"}');
    final otherLeft = File('$folder/activity-2.json.tmp-123-5')
      ..writeAsStringSync('{}');

    await store.delete('activity-1');

    expect(left.existsSync(), isFalse);
    expect(otherLeft.existsSync(), isTrue);
    expect(await store.load('activity-2'), isNotNull);
  });

  test('P1-61 deleteAll removes a batch with its leftover copies in one go; '
      'allowSaves lets a kept session save again (Codex round 11)', () async {
    for (final id in ['a-1', 'a-2', 'a-3']) {
      await store.save(_summary(id));
    }
    final folder = '${root.path}/summaries-v1';
    final leftover = File('$folder/a-2.json.tmp-9-9')..writeAsStringSync('x');

    final failed = await store.deleteAll(['a-1', 'a-2']);

    expect(failed, isEmpty);
    expect(await store.load('a-1'), isNull);
    expect(await store.load('a-2'), isNull);
    expect(leftover.existsSync(), isFalse);
    expect(await store.load('a-3'), isNotNull);

    store.allowSaves(['a-1']);
    await store.save(_summary('a-1'));
    expect(await store.load('a-1'), isNotNull);
    await expectLater(store.save(_summary('a-2')), throwsA(isA<StateError>()));
  });
}
