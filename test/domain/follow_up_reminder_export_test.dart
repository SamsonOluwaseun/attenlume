import 'dart:convert';
import 'dart:io';

import 'package:attenlume/data/filesystem/export_writer.dart';
import 'package:attenlume/domain/models/enums.dart';
import 'package:attenlume/domain/services/export_import_service.dart';
import 'package:attenlume/domain/services/export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../fixtures/fake_free_space_probe.dart';
import '../fixtures/fixtures.dart';

Future<ExportWriteResult> _inlineWriter(
  ExportWritePlan plan, {
  void Function(ExportWriteProgress progress)? onProgress,
  Future<void>? cancel,
}) {
  var cancelled = false;
  cancel?.then((_) => cancelled = true);
  return writeExport(
    plan,
    onProgress: onProgress,
    isCancelled: () => cancelled,
  );
}

void main() {
  late Directory tempDir;
  late Directory mediaDir;
  late Directory outDir;
  late TestData t;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('attenlume_p3_05_export_');
    mediaDir = Directory(p.join(tempDir.path, 'media'))..createSync();
    outDir = Directory(p.join(tempDir.path, 'out'))..createSync();
    t = TestData();
  });

  tearDown(() async {
    await t.close();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  test('P3-05 FR-ACT-08 activity.json exports and re-imports reminder without contact details', () async {
    final conf = await t.conference();
    final reminderUtc = DateTime.utc(2026, 11, 10, 9, 0);
    await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Conversation with Sam',
      contactName: 'Sam Sample',
      contactDetails: 'sam@samlytics.invalid',
      followUpText: 'Email slides by Friday',
      followUpReminderUtc: reminderUtc,
      followUpDone: false,
    );

    final exporter = ExportService(
      conferences: t.conferences,
      activities: t.activities,
      media: t.media,
      cuts: t.cuts,
      jobs: t.exports,
      mediaRoot: () async => mediaDir,
      tempRoot: () async => tempDir,
      freeSpace: FakeFreeSpaceProbe(64 << 30),
      writer: _inlineWriter,
      clock: t.clock.call,
    );

    final outcome = await exporter.run(
      ExportRequest(
        conferenceId: conf.id,
        content: ExportContent.textOnly,
        format: ExportFormat.folder,
      ),
      destinationParent: outDir.path,
    );

    final jsonFile = Directory(outcome.outputPath)
        .listSync(recursive: true)
        .whereType<File>()
        .singleWhere((f) => p.basename(f.path) == 'activity.json');
    final raw = await jsonFile.readAsString();
    final map = jsonDecode(raw) as Map<String, Object?>;

    expect(map['follow_up_reminder_utc'], reminderUtc.toIso8601String());
    expect(map['follow_up_done'], isFalse);
    // ADR-040: contact names and details are never exported.
    expect(raw, isNot(contains('Sam Sample')));
    expect(raw, isNot(contains('sam@samlytics.invalid')));

    // Re-import into a fresh database.
    final t2 = TestData();
    addTearDown(t2.close);
    final importer = ExportImportService(
      db: t2.db,
      activities: t2.activities,
      mediaRoot: () async =>
          Directory(p.join(tempDir.path, 'media2'))..createSync(),
      freeSpace: FakeFreeSpaceProbe(64 << 30),
      clock: t2.clock.call,
    );

    final prepared = await importer.prepare(outcome.outputPath);
    final summary = await importer.commit(prepared);
    final importedActs = await t2.activities.listForConference(
      summary.conferenceId,
    );
    expect(importedActs, hasLength(1));
    expect(importedActs.single.followUpText, 'Email slides by Friday');
    expect(importedActs.single.followUpReminderUtc, reminderUtc);
    expect(importedActs.single.followUpDone, isFalse);
  });
}
