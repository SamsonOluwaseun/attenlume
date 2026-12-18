import 'dart:async';
import 'dart:io';

import 'package:attenlume/data/ai/summary_store.dart';
import 'package:attenlume/data/filesystem/deleting_area.dart';
import 'package:attenlume/data/filesystem/move_merging.dart';
import 'package:attenlume/data/transcription/transcript_store.dart';
import 'package:attenlume/domain/ai/session_summary.dart';
import 'package:attenlume/domain/transcription/transcript.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../domain/transcription/transcript_test.dart' show sampleDocument;

void main() {
  late Directory root;
  late DeletingArea area;
  const conf = 'conf-1';

  setUp(() {
    root = Directory.systemTemp.createTempSync('deleting_area_test');
    area = DeletingArea(() async => root);
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  TranscriptDocument transcriptOf(String id) => TranscriptDocument.fromJson({
    ...sampleDocument().toJson(),
    'activityId': id,
  });

  SessionSummary summaryOf(String id, [String text = 'Keynote.']) =>
      SessionSummary(
        activityId: id,
        modelId: 'test-model',
        createdAt: DateTime.utc(2026, 12, 18),
        materialFingerprint: 'f',
        summary: 'Samlytics Conference 2026: $text',
        points: const [],
      );

  File mediaFile(String conferenceId, String rel) => File(
    p.joinAll([
      root.path,
      'media',
      'conferences',
      conferenceId,
      ...rel.split('/'),
    ]),
  );

  Directory staged(String conferenceId) =>
      Directory(p.join(root.path, DeletingArea.folderName, conferenceId));

  /// A conference with two sessions: audio, a photo, transcripts, summaries.
  Future<void> seed() async {
    for (final id in ['s-1', 's-2']) {
      mediaFile(conf, 'activities/$id/audio/segment-001.m4a')
        ..createSync(recursive: true)
        ..writeAsStringSync('audio $id');
      await TranscriptStore(root).saveOriginal(transcriptOf(id));
      await SummaryStore(root).save(summaryOf(id));
    }
    mediaFile(conf, 'activities/s-1/photos/p.jpg')
      ..createSync(recursive: true)
      ..writeAsStringSync('photo');
  }

  Future<void> expectAllInPlace() async {
    for (final id in ['s-1', 's-2']) {
      expect(
        mediaFile(
          conf,
          'activities/$id/audio/segment-001.m4a',
        ).readAsStringSync(),
        'audio $id',
      );
      expect(
        await TranscriptStore(root).listDocuments(activityId: id),
        hasLength(1),
      );
      expect((await SummaryStore(root).load(id))!.activityId, id);
    }
    expect(mediaFile(conf, 'activities/s-1/photos/p.jpg').existsSync(), isTrue);
  }

  test('P1-64 FR-CONF-08 stage moves media, transcripts and summaries aside '
      'and refuses text saves meanwhile; restore puts them all back', () async {
    await seed();
    await area.stage(conf, ['s-1', 's-2']);

    expect(
      Directory(p.join(root.path, 'media', 'conferences', conf)).existsSync(),
      isFalse,
    );
    expect(await TranscriptStore(root).listDocuments(), isEmpty);
    expect(await SummaryStore(root).load('s-1'), isNull);
    expect(
      File(
        p.join(
          staged(conf).path,
          'media',
          'activities',
          's-1',
          'photos',
          'p.jpg',
        ),
      ).existsSync(),
      isTrue,
    );
    // A transcription or summary finishing now must not save text back.
    await expectLater(
      SummaryStore(root).save(summaryOf('s-1', 'late')),
      throwsStateError,
    );
    await expectLater(
      TranscriptStore(root).saveOriginal(transcriptOf('s-2')),
      throwsStateError,
    );

    expect(await area.restore(conf, ['s-1', 's-2']), 0);
    await expectAllInPlace();
    expect(staged(conf).existsSync(), isFalse);
    // Saves are allowed again.
    await SummaryStore(root).save(summaryOf('s-1', 'after'));
  });

  test(
    'P1-64 FR-CONF-08 remove deletes what was staged and nothing else',
    () async {
      await seed();
      mediaFile('conf-other', 'activities/o-1/audio/segment-001.m4a')
        ..createSync(recursive: true)
        ..writeAsStringSync('keep');
      await TranscriptStore(root).saveOriginal(transcriptOf('o-1'));

      await area.stage(conf, ['s-1', 's-2']);
      expect(await area.remove(conf), isTrue);

      expect(staged(conf).existsSync(), isFalse);
      expect(
        await TranscriptStore(root).listDocuments(activityId: 's-1'),
        isEmpty,
      );
      expect(await SummaryStore(root).load('s-2'), isNull);
      expect(
        mediaFile(
          'conf-other',
          'activities/o-1/audio/segment-001.m4a',
        ).readAsStringSync(),
        'keep',
      );
      expect(
        await TranscriptStore(root).listDocuments(activityId: 'o-1'),
        hasLength(1),
      );
    },
  );

  test('P1-64 FR-CONF-08 a stage that fails part way puts back what moved and '
      'rethrows; nothing is lost', () async {
    await seed();
    // s-2's summary is a folder, not a file: staging it is refused.
    final summary = File(p.join(root.path, 'summaries-v1', 's-2.json'));
    summary.deleteSync();
    Directory(summary.path).createSync();

    await expectLater(
      area.stage(conf, ['s-1', 's-2']),
      throwsA(isA<FileSystemException>()),
    );

    expect(
      mediaFile(conf, 'activities/s-1/audio/segment-001.m4a').existsSync(),
      isTrue,
    );
    expect(await TranscriptStore(root).listDocuments(), hasLength(2));
    expect((await SummaryStore(root).load('s-1'))!.activityId, 's-1');
    expect(staged(conf).existsSync(), isFalse);
    // Saves were allowed again.
    await SummaryStore(root).save(summaryOf('s-1', 'after'));
  });

  test('P1-64 FR-CONF-08 restore merges with files made meanwhile and never '
      'overwrites them', () async {
    await seed();
    await area.stage(conf, ['s-1', 's-2']);
    // A recording started into the conference folder meanwhile (P1-63), and
    // its summary place was taken.
    mediaFile(conf, 'activities/s-3/audio/segment-001.m4a')
      ..createSync(recursive: true)
      ..writeAsStringSync('new');
    mediaFile(conf, 'activities/s-1/photos/p.jpg')
      ..createSync(recursive: true)
      ..writeAsStringSync('clash');

    expect(await area.restore(conf, ['s-1', 's-2']), 1);

    expect(
      mediaFile(
        conf,
        'activities/s-3/audio/segment-001.m4a',
      ).readAsStringSync(),
      'new',
    );
    expect(
      mediaFile(conf, 'activities/s-1/photos/p.jpg').readAsStringSync(),
      'clash',
    );
    expect(
      mediaFile(
        conf,
        'activities/s-1/audio/segment-001.m4a',
      ).readAsStringSync(),
      'audio s-1',
    );
    expect(await TranscriptStore(root).listDocuments(), hasLength(2));
    // The clashing photo stays staged, never deleted.
    expect(
      File(
        p.join(
          staged(conf).path,
          'media',
          'activities',
          's-1',
          'photos',
          'p.jpg',
        ),
      ).readAsStringSync(),
      'photo',
    );
  });

  test('P1-64 FR-CONF-08 at start-up a delete cut short is undone when the '
      'conference still exists and finished when it is gone', () async {
    await seed();
    await area.stage(conf, ['s-1', 's-2']);
    mediaFile('conf-2', 'activities/t-1/audio/segment-001.m4a')
      ..createSync(recursive: true)
      ..writeAsStringSync('gone');
    await TranscriptStore(root).saveOriginal(transcriptOf('t-1'));
    await area.stage('conf-2', ['t-1']);
    // The app stops here. Stores and the area start afresh.
    TranscriptStore(root).allowSaves('t-1');
    final fresh = DeletingArea(() async => root);

    final result = await fresh.settle((id) async => id == conf);

    expect(result.restored, 1);
    expect(result.removed, 1);
    expect(result.leftBehind, 0);
    await expectAllInPlace();
    expect(
      Directory(p.join(root.path, DeletingArea.folderName)).listSync(),
      isEmpty,
    );
    expect(
      await TranscriptStore(root).listDocuments(activityId: 't-1'),
      isEmpty,
    );
    expect(
      mediaFile('conf-2', 'activities/t-1/audio/segment-001.m4a').existsSync(),
      isFalse,
    );
  });

  test('P1-64 FR-CONF-08 start-up leaves a delete in progress alone, and a '
      'conference whose check fails for the next start', () async {
    await seed();
    await area.stage(conf, ['s-1', 's-2']);

    var asked = 0;
    final busy = await area.settle((id) async {
      asked++;
      return false;
    });
    expect(asked, 0);
    expect(busy.removed, 0);
    expect(staged(conf).existsSync(), isTrue);

    // After a restart (a fresh area), a failing check leaves it staged.
    final fresh = DeletingArea(() async => root);
    final failed = await fresh.settle((id) async => throw StateError('locked'));
    expect(failed.leftBehind, 1);
    expect(failed.restored + failed.removed, 0);
    expect(staged(conf).existsSync(), isTrue);
  });

  /// Stages [conf], then has a restore leave the clashing photo staged.
  Future<void> leaveAClash() async {
    await seed();
    await area.stage(conf, ['s-1', 's-2']);
    mediaFile(conf, 'activities/s-1/photos/p.jpg')
      ..createSync(recursive: true)
      ..writeAsStringSync('clash');
    expect(await area.restore(conf, ['s-1', 's-2']), 1);
  }

  test('P1-64 FR-CONF-08 a restore step that fails does not stop the others, '
      'saves are allowed again, and the error is rethrown', () async {
    await seed();
    await area.stage(conf, ['s-1', 's-2']);
    // The media folder cannot go back: its parent is now a file.
    final conferences = Directory(p.join(root.path, 'media', 'conferences'))
      ..deleteSync(recursive: true);
    File(conferences.path).writeAsStringSync('in the way');

    await expectLater(
      area.restore(conf, ['s-1', 's-2']),
      throwsA(isA<FileSystemException>()),
    );

    // Transcripts and summaries still came back, and take saves again.
    expect(await TranscriptStore(root).listDocuments(), hasLength(2));
    expect((await SummaryStore(root).load('s-2'))!.activityId, 's-2');
    await SummaryStore(root).save(summaryOf('s-1', 'after'));
    await TranscriptStore(root).saveOriginal(transcriptOf('s-2'));
    // The media stays staged for the next start.
    expect(Directory(p.join(staged(conf).path, 'media')).existsSync(), isTrue);
  });

  test('P1-64 FR-CONF-08 files an earlier attempt left staged never block a '
      'later delete, and go with it', () async {
    await leaveAClash();

    await area.stage(conf, ['s-1', 's-2']);
    expect(
      Directory(p.join(staged(conf).path, 'media-1')).existsSync(),
      isTrue,
    );
    expect(await area.remove(conf), isTrue);

    expect(staged(conf).existsSync(), isFalse);
    expect(
      Directory(p.join(root.path, 'media', 'conferences', conf)).existsSync(),
      isFalse,
    );
  });

  test('P1-64 FR-CONF-08 a later attempt that is undone puts its own files '
      'back first and keeps the earlier clash aside', () async {
    await leaveAClash();

    await area.stage(conf, ['s-1', 's-2']);
    expect(await area.restore(conf, ['s-1', 's-2']), 1);

    expect(
      mediaFile(conf, 'activities/s-1/photos/p.jpg').readAsStringSync(),
      'clash',
    );
    await expectAllInPlace();
    expect(
      File(
        p.join(
          staged(conf).path,
          'media',
          'activities',
          's-1',
          'photos',
          'p.jpg',
        ),
      ).readAsStringSync(),
      'photo',
    );
  });

  test('P1-64 FR-CONF-08 a media folder recreated while the files were aside '
      'goes when the records are gone', () async {
    await seed();
    await area.stage(conf, ['s-1', 's-2']);
    // An import finished meanwhile.
    mediaFile(conf, 'activities/s-1/audio/segment-003.m4a')
      ..createSync(recursive: true)
      ..writeAsStringSync('late');
    expect(await area.remove(conf), isTrue);
    expect(
      Directory(p.join(root.path, 'media', 'conferences', conf)).existsSync(),
      isFalse,
    );

    // The same at start-up, when the app stopped before remove.
    mediaFile('conf-2', 'activities/t-1/audio/segment-001.m4a')
      ..createSync(recursive: true)
      ..writeAsStringSync('gone');
    await area.stage('conf-2', ['t-1']);
    mediaFile('conf-2', 'activities/t-1/photos/late.jpg')
      ..createSync(recursive: true)
      ..writeAsStringSync('late');
    final fresh = DeletingArea(() async => root);
    expect((await fresh.settle((id) async => false)).removed, 1);
    expect(
      Directory(p.join(root.path, 'media', 'conferences', 'conf-2'))
          .existsSync(),
      isFalse,
    );
  });

  test('P1-64 FR-CONF-08 a delete cannot start while start-up is settling '
      'the same conference', () async {
    await leaveAClash();
    final asked = Completer<void>();
    final check = Completer<bool>();
    final settling = area.settle((id) {
      asked.complete();
      return check.future;
    });
    await asked.future;

    await expectLater(area.stage(conf, ['s-1', 's-2']), throwsStateError);

    check.complete(true);
    expect((await settling).leftBehind, 1);
    // Once settled, a delete can start.
    await area.stage(conf, ['s-1', 's-2']);
    expect(await area.remove(conf), isTrue);
  });

  test(
    'P1-64 moveMerging never overwrites and removes an emptied source',
    () async {
      final from = Directory(p.join(root.path, 'from'))..createSync();
      final to = Directory(p.join(root.path, 'to'))..createSync();
      File(p.join(from.path, 'a.txt')).writeAsStringSync('a');
      File(p.join(from.path, 'b.txt')).writeAsStringSync('b-old');
      File(p.join(to.path, 'b.txt')).writeAsStringSync('b-new');
      Directory(p.join(from.path, 'sub')).createSync();
      File(p.join(from.path, 'sub', 'c.txt')).writeAsStringSync('c');

      expect(await moveMerging(from.path, to.path), 1);
      expect(File(p.join(to.path, 'a.txt')).readAsStringSync(), 'a');
      expect(File(p.join(to.path, 'b.txt')).readAsStringSync(), 'b-new');
      expect(File(p.join(to.path, 'sub', 'c.txt')).readAsStringSync(), 'c');
      expect(File(p.join(from.path, 'b.txt')).readAsStringSync(), 'b-old');

      File(p.join(from.path, 'b.txt')).deleteSync();
      expect(await moveMerging(from.path, to.path), 0);
      expect(from.existsSync(), isFalse);
      expect(await moveMerging(from.path, to.path), 0); // missing source
    },
  );
}
