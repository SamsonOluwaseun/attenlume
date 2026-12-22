import 'dart:io';

import 'package:attenlume/data/ai/writing_store.dart';
import 'package:attenlume/domain/ai/conference_writing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory media;
  late WritingStore store;

  setUp(() async {
    media = await Directory.systemTemp.createTemp('attenlume_writing_');
    store = WritingStore(media);
  });

  tearDown(() async {
    if (media.existsSync()) await media.delete(recursive: true);
  });

  WritingDraft draft(WritingKind kind, {String text = 'A draft'}) =>
      WritingDraft(
        conferenceId: 'conf-1',
        kind: kind,
        modelId: 'gemma',
        createdAt: DateTime.utc(2026, 12, 22),
        text: text,
        sourcesFingerprint: 'fp',
        sessionIds: const ['a'],
      );

  test('P3-03 a draft is kept in the conference folder, so archive and '
      'the staged conference delete (ADR-087) carry it', () async {
    await store.save(draft(WritingKind.outline));
    final file = File(
      p.join(media.path, 'conferences', 'conf-1', 'writing', 'outline.json'),
    );
    expect(file.existsSync(), isTrue);
    expect((await store.load('conf-1', WritingKind.outline))!.text, 'A draft');
    expect(await store.load('conf-1', WritingKind.blog), isNull);
    expect(await store.load('conf-2', WritingKind.outline), isNull);
  });

  test('P3-03 a new draft replaces the old one and leaves no temporary '
      'files', () async {
    await store.save(draft(WritingKind.linkedin));
    await store.save(draft(WritingKind.linkedin, text: 'Second'));
    expect((await store.load('conf-1', WritingKind.linkedin))!.text, 'Second');
    final names = Directory(
      p.join(media.path, 'conferences', 'conf-1', 'writing'),
    ).listSync().map((e) => p.basename(e.path));
    expect(names, ['linkedin.json']);
  });

  test('P3-03 an unreadable draft throws FormatException; saving replaces '
      'it', () async {
    final folder = Directory(
      p.join(media.path, 'conferences', 'conf-1', 'writing'),
    )..createSync(recursive: true);
    File(p.join(folder.path, 'blog.json')).writeAsStringSync('{broken');
    await expectLater(
      store.load('conf-1', WritingKind.blog),
      throwsFormatException,
    );
    await store.save(draft(WritingKind.blog));
    expect((await store.load('conf-1', WritingKind.blog))!.text, 'A draft');
  });

  test('P3-03 a file in place of the writing folder is refused, never '
      'written through', () async {
    Directory(p.join(media.path, 'conferences', 'conf-1'))
        .createSync(recursive: true);
    File(p.join(media.path, 'conferences', 'conf-1', 'writing'))
        .writeAsStringSync('not a folder');
    await expectLater(
      store.save(draft(WritingKind.briefing)),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('P3-03 loading checks the folders too: a file in the writing '
      "folder's place is refused (Codex review round 5)", () async {
    Directory(p.join(media.path, 'conferences', 'conf-1'))
        .createSync(recursive: true);
    File(p.join(media.path, 'conferences', 'conf-1', 'writing'))
        .writeAsStringSync('not a folder');
    await expectLater(
      store.load('conf-1', WritingKind.briefing),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('P3-03 identifiers that could leave the folder are refused', () async {
    await expectLater(
      store.load('../escape', WritingKind.briefing),
      throwsArgumentError,
    );
  });
}
