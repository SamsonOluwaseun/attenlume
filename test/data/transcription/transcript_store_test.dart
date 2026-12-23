import 'dart:convert';
import 'dart:io';

import 'package:attenlume/data/transcription/transcript_store.dart';
import 'package:attenlume/domain/transcription/transcript.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../domain/transcription/transcript_test.dart' show sampleDocument;

void main() {
  late Directory root;
  late TranscriptStore store;
  File documentFile() =>
      File('${root.path}/transcripts-v1/activity-1/segment-1.json');
  Future<TranscriptLoadResult> load() =>
      store.load(activityId: 'activity-1', segmentId: 'segment-1');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('attenlume_transcript_test_');
    store = TranscriptStore(root);
  });
  tearDown(() async => root.delete(recursive: true));

  test('P3-03 a scan limited to some sessions opens only their folders '
      '(Codex review round 43)', () async {
    await store.saveOriginal(sampleDocument());
    final other = Directory('${root.path}/transcripts-v1/activity-2')
      ..createSync(recursive: true);
    File('${other.path}/segment-9.json').writeAsStringSync('not json');
    expect(
      (await store.inspectDocuments()).keys,
      contains('activity-2/segment-9'),
    );
    final scoped = await store.inspectDocuments(activityIds: {'activity-1'});
    expect(scoped.keys, ['activity-1/segment-1']);
    expect(
      (await store.listDocuments(activityIds: {'activity-1'}))
          .single
          .activityId,
      'activity-1',
    );
    expect(await store.listDocuments(activityIds: {}), isEmpty);
  });

  test(
    'FR-TRN-08 completed original and edits persist through store recreation',
    () async {
      expect((await load()).state, TranscriptLoadState.missing);
      await store.saveOriginal(sampleDocument());
      await store.saveCorrections(
        activityId: 'activity-1',
        segmentId: 'segment-1',
        corrections: {0: 'Corrected text'},
      );
      store = TranscriptStore(root);
      final saved = (await load()).document!;
      expect(saved.machineSpans[0].text, contains('Caf\u00e9'));
      expect(saved.corrections, {0: 'Corrected text'});
      expect(
        utf8.decode(await documentFile().readAsBytes()),
        contains('Caf\u00e9'),
      );
      expect(
        root
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.contains('.tmp-')),
        isEmpty,
      );
    },
  );

  test('FR-TRN-06 retry keeps completed text and corrections; different machine result cannot overwrite it', () async {
    await store.saveOriginal(sampleDocument());
    await store.saveCorrections(
      activityId: 'activity-1',
      segmentId: 'segment-1',
      corrections: {1: 'Keep this edit'},
    );
    await store.saveOriginal(sampleDocument());
    expect((await load()).document!.corrections, {1: 'Keep this edit'});
    final different = TranscriptDocument(
      activityId: 'activity-1',
      segmentId: 'segment-1',
      createdAt: DateTime.now(),
      machineSpans: [
        TranscriptSpan(
          start: Duration.zero,
          end: const Duration(seconds: 1),
          text: 'Different run',
        ),
      ],
    );
    await expectLater(store.saveOriginal(different), throwsStateError);
    expect((await load()).document!.corrections, {1: 'Keep this edit'});
  });

  test('FR-TRN-08 concurrent store instances serialize correction writes atomically', () async {
    await store.saveOriginal(sampleDocument());
    final other = TranscriptStore(root);
    await Future.wait([
      store.saveCorrections(
        activityId: 'activity-1',
        segmentId: 'segment-1',
        corrections: {0: 'first'},
      ),
      other.saveCorrections(
        activityId: 'activity-1',
        segmentId: 'segment-1',
        corrections: {1: 'second'},
      ),
    ]);
    expect((await load()).document!.corrections, {1: 'second'});
    expect((await load()).document!.machineSpans.length, 2);
  });

  test('FR-TRN-08 failed corrections preserve original bytes and unrelated media/model files', () async {
    final audio = File('${root.path}/original.m4a')
      ..writeAsBytesSync([1, 2, 3]);
    final model = File('${root.path}/model.bin')..writeAsBytesSync([4, 5]);
    await store.saveOriginal(sampleDocument());
    final previous = await documentFile().readAsBytes();
    await expectLater(
      store.saveCorrections(
        activityId: 'activity-1',
        segmentId: 'segment-1',
        corrections: {100: 'invalid'},
      ),
      throwsArgumentError,
    );
    expect(await documentFile().readAsBytes(), previous);
    expect(await audio.readAsBytes(), [1, 2, 3]);
    await model
        .delete(); // Model removal has no transcript/audio lifecycle effect.
    expect((await load()).state, TranscriptLoadState.ready);
    expect(await audio.readAsBytes(), [1, 2, 3]);
  });

  test(
    'FR-TRN-08 corrupt, wrong-identity and unsupported data remain untouched',
    () async {
      await documentFile().parent.create(recursive: true);
      final valid = sampleDocument().toJson();
      final cases = <List<int>>[
        utf8.encode('{broken'),
        [0xff],
        utf8.encode('[]'),
        utf8.encode(jsonEncode({...valid, 'version': 99})),
        utf8.encode(jsonEncode({...valid, 'activityId': 'other-activity'})),
        utf8.encode(
          jsonEncode({
            ...valid,
            'machineSpans': [
              {'startMs': -1, 'endMs': 0, 'text': 'invalid'},
            ],
          }),
        ),
      ];
      for (final bytes in cases) {
        await documentFile().writeAsBytes(bytes);
        expect((await load()).state, TranscriptLoadState.corrupt);
        await expectLater(
          store.saveOriginal(sampleDocument()),
          throwsStateError,
        );
        expect(await documentFile().readAsBytes(), bytes);
      }
    },
  );

  test(
    'FR-TRN-08 path traversal and directory substitutions cannot touch media',
    () async {
      await expectLater(
        store.load(activityId: '../escape', segmentId: 'segment-1'),
        throwsArgumentError,
      );
      await documentFile().create(recursive: true);
      await documentFile().delete();
      await Directory(documentFile().path).create();
      expect((await load()).state, TranscriptLoadState.unavailable);
      await expectLater(store.saveOriginal(sampleDocument()), throwsStateError);
    },
  );

  test('FR-TRN-08 interrupted sibling temporary file is never treated as completed output', () async {
    await documentFile().parent.create(recursive: true);
    final incomplete = File('${documentFile().path}.tmp-interrupted');
    await incomplete.writeAsString('{partial');
    expect((await load()).state, TranscriptLoadState.missing);
    await store.saveOriginal(sampleDocument());
    expect((await load()).state, TranscriptLoadState.ready);
    expect(await incomplete.readAsString(), '{partial');
  });
  test(
    'FR-TRN-08 discovery reloads ready documents and exposes corrupt entries',
    () async {
      await store.saveOriginal(sampleDocument());
      await File('${documentFile().parent.path}/corrupt.json')
          .writeAsString('{broken');
      await File('${documentFile().parent.path}/pending.json.tmp')
          .writeAsString('{partial');
      await File('${documentFile().parent.path}/not-a-record.txt')
          .writeAsString('ignored');
      store = TranscriptStore(root);
      final found = await store.listDocuments();
      expect(found.single.segmentId, 'segment-1');
      expect(await store.listDocuments(activityId: 'other-activity'), isEmpty);
      final inspected = await store.inspectDocuments(activityId: 'activity-1');
      expect(inspected.keys, ['activity-1/corrupt', 'activity-1/segment-1']);
      expect(
        inspected['activity-1/corrupt']!.state,
        TranscriptLoadState.corrupt,
      );
      expect(
        inspected['activity-1/segment-1']!.state,
        TranscriptLoadState.ready,
      );
    },
  );

  test('P1-61 deleting a session removes all its transcript files and '
      'nothing else', () async {
    await store.saveOriginal(sampleDocument());
    final other = File('${root.path}/transcripts-v1/activity-2/segment-1.json')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{}');
    File('${root.path}/transcripts-v1/activity-1/segment-1.json.superseded-1')
        .writeAsStringSync('old');

    await store.deleteActivity('activity-1');

    expect(
      Directory('${root.path}/transcripts-v1/activity-1').existsSync(),
      isFalse,
    );
    expect(other.existsSync(), isTrue);
    expect((await load()).state, TranscriptLoadState.missing);
    // Nothing saved is not an error.
    await store.deleteActivity('activity-3');
  });

  test('P1-61 a file in place of the session folder is refused', () async {
    File('${root.path}/transcripts-v1/activity-1')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('not a folder');
    await expectLater(
      store.deleteActivity('activity-1'),
      throwsA(isA<FileSystemException>()),
    );
    expect(File('${root.path}/transcripts-v1/activity-1').existsSync(), isTrue);
  });

  test('P1-61 a write in progress finishes before its session is deleted, '
      'leaving no partial files (Codex round 1)', () async {
    final writing = store.saveOriginal(sampleDocument());
    final deleting = store.deleteActivity('activity-1');
    await Future.wait([writing, deleting]);

    expect(
      Directory('${root.path}/transcripts-v1/activity-1').existsSync(),
      isFalse,
    );
    expect(
      root.listSync(recursive: true).where((e) => e.path.contains('.tmp-')),
      isEmpty,
    );
  });

  test('P1-61 a transcription finished after its session was deleted does '
      'not save its text back (Codex round 6)', () async {
    await store.saveOriginal(sampleDocument());
    await store.deleteActivity('activity-1');

    await expectLater(
      store.saveOriginal(sampleDocument()),
      throwsA(isA<StateError>()),
    );
    expect(
      Directory('${root.path}/transcripts-v1/activity-1').existsSync(),
      isFalse,
    );
  });

  test(
    'P1-61 a save queued behind the delete is refused (Codex round 6)',
    () async {
      final deleting = store.deleteActivity('activity-1');
      final saving = store.saveOriginal(sampleDocument());
      await deleting;
      await expectLater(saving, throwsA(isA<StateError>()));
      expect(
        Directory('${root.path}/transcripts-v1/activity-1').existsSync(),
        isFalse,
      );
    },
  );

  test('P1-61 a file in place of the transcripts folder is refused on save '
      'and delete', () async {
    File('${root.path}/transcripts-v1').writeAsStringSync('not a folder');
    // Refused either way; the folder's stand-in is never written through.
    await expectLater(store.saveOriginal(sampleDocument()), throwsA(anything));
    await expectLater(
      store.deleteActivity('activity-1'),
      throwsA(isA<FileSystemException>()),
    );
    expect(File('${root.path}/transcripts-v1').existsSync(), isTrue);
  });

  test('P1-61 a scan skips a deleted session and survives one being deleted '
      'meanwhile (Codex round 9)', () async {
    TranscriptDocument other(String id) => TranscriptDocument.fromJson({
      ...sampleDocument().toJson(),
      'activityId': id,
    });
    for (var round = 0; round < 10; round++) {
      final gone = 'gone-$round';
      await store.saveOriginal(other(gone));
      await store.saveOriginal(other('kept'));
      final scan = store.inspectDocuments();
      await store.deleteActivity(gone);
      final found = await scan;
      expect(found.keys, contains('kept/segment-1'));
      expect(
        (await store.inspectDocuments()).keys.where((k) => k.startsWith(gone)),
        isEmpty,
      );
    }
    // A stale folder of a deleted session (left by another process) is
    // not listed again.
    Directory('${root.path}/transcripts-v1/gone-0').createSync();
    File('${root.path}/transcripts-v1/gone-0/segment-1.json')
        .writeAsStringSync(jsonEncode(other('gone-0').toJson()));
    expect(await store.listDocuments(activityId: 'gone-0'), isEmpty);
  });

  test('P1-61 allowSaves lets a session whose deletion did not go ahead save '
      'again', () async {
    await store.deleteActivity('activity-1');
    store.allowSaves('activity-1');
    await store.saveOriginal(sampleDocument());
    expect((await store.listDocuments(activityId: 'activity-1')), hasLength(1));
  });
}
