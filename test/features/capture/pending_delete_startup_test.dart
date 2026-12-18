import 'dart:io';

import 'package:attenlume/data/filesystem/deleting_area.dart';
import 'package:attenlume/data/local_database/app_database.dart';
import 'package:attenlume/data/local_database/database_provider.dart';
import 'package:attenlume/data/repositories/conference_repository.dart';
import 'package:attenlume/domain/services/crash_recovery_service.dart';
import 'package:attenlume/features/capture/recording_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _RecordingRecovery implements CrashRecoveryService {
  _RecordingRecovery(this.onReconcile);

  final void Function() onReconcile;

  @override
  Future<RecoveryReport> reconcile() async {
    onReconcile();
    return RecoveryReport.empty;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory root;
  late AppDatabase db;

  setUp(() {
    root = Directory.systemTemp.createTempSync('pending_delete_startup');
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  test('P1-64 FR-CONF-08 FR-REC-08 start-up puts back a cut-short delete of '
      'a conference that still exists, removes one that is gone, and does '
      'so before crash recovery looks at the media folders', () async {
    final kept = await ConferenceRepository(db)
        .create(name: 'Samlytics Conference 2026', timezone: 'Europe/London');
    File stagedAudio(String id) => File(
      p.join(
        root.path,
        DeletingArea.folderName,
        id,
        'media',
        'activities',
        'a-1',
        'audio',
        'segment-001.m4a',
      ),
    );
    stagedAudio(kept.id)
      ..createSync(recursive: true)
      ..writeAsStringSync('kept');
    stagedAudio('gone-conference')
      ..createSync(recursive: true)
      ..writeAsStringSync('gone');
    final restored = File(
      p.join(
        root.path,
        'media',
        'conferences',
        kept.id,
        'activities',
        'a-1',
        'audio',
        'segment-001.m4a',
      ),
    );
    bool? inPlaceAtReconcile;

    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        mediaRootProvider.overrideWithValue(
          () async => Directory(p.join(root.path, 'media')),
        ),
        crashRecoveryServiceProvider.overrideWithValue(
          _RecordingRecovery(() => inPlaceAtReconcile = restored.existsSync()),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(crashRecoveryReportProvider.future);

    expect(inPlaceAtReconcile, isTrue);
    expect(restored.readAsStringSync(), 'kept');
    expect(
      Directory(p.join(root.path, DeletingArea.folderName)).listSync(),
      isEmpty,
    );
  });
}
