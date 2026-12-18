import 'dart:async';
import 'dart:io';

import 'package:attenlume/data/transcription/transcript_store.dart';
import 'package:attenlume/domain/transcription/transcript.dart';
import 'package:attenlume/domain/transcription/transcription_engine.dart';
import 'package:attenlume/features/transcription/transcription_controller.dart';
import 'package:flutter_test/flutter_test.dart';

class _Models implements PilotModelManager {
  bool installed = false;
  int downloads = 0;
  int removals = 0;
  Completer<void>? cancelGate;
  bool failCancel = false;
  @override
  String get name => 'English pilot';
  @override
  int get downloadBytes => 1024;
  @override
  String get directory => 'model';
  @override
  Future<bool> isInstalled() async => installed;
  @override
  Future<bool> hasFiles() async => installed;
  @override
  Future<void> install(void Function(double) onProgress) async {
    downloads++;
    onProgress(1);
    installed = true;
  }

  @override
  Future<void> cancelInstall() async {
    await cancelGate?.future;
    if (failCancel) throw StateError('Synthetic model cancellation failure');
  }

  @override
  Future<void> remove() async {
    removals++;
    installed = false;
  }
}

class _Engine implements TranscriptionEngine {
  Completer<List<TranscriptSpan>>? gate;

  /// Audio paths that fail with an engine error (P2-15).
  final failing = <String>{};

  /// Audio paths in which no speech is recognised.
  final silent = <String>{};
  final heard = <String>[];
  int cancellations = 0;
  int disposals = 0;
  String text = 'Samlytics Data Services';
  @override
  Future<List<TranscriptSpan>> transcribe({
    required String audioPath,
    required String modelDirectory,
    required void Function(double) onProgress,
  }) async {
    heard.add(audioPath);
    onProgress(0.5);
    if (failing.contains(audioPath)) {
      throw StateError('Synthetic decoder failure');
    }
    if (silent.contains(audioPath)) return const [];
    return gate?.future ??
        [
          TranscriptSpan(
            start: Duration.zero,
            end: const Duration(seconds: 1),
            text: text,
          ),
        ];
  }

  @override
  Future<void> cancel() async {
    cancellations++;
    if (gate != null && !gate!.isCompleted) {
      gate!.completeError(const TranscriptionCancelledException());
    }
  }

  @override
  Future<void> dispose() async {
    disposals++;
  }
}

class _FailingCorrectionsStore extends TranscriptStore {
  _FailingCorrectionsStore(super.root);
  int attempts = 0;

  @override
  Future<TranscriptDocument> saveCorrections({
    required String activityId,
    required String segmentId,
    required Map<int, String> corrections,
  }) async {
    attempts++;
    throw const FileSystemException('disk full');
  }
}

class _GatedStore extends TranscriptStore {
  _GatedStore(super.root);
  final entered = Completer<void>();
  final gate = Completer<void>();
  final saveEntered = Completer<void>();
  final saveGate = Completer<void>();
  bool gateLoad = false;
  bool gateSave = false;

  @override
  Future<TranscriptLoadResult> load({
    required String activityId,
    required String segmentId,
  }) async {
    if (gateLoad) {
      gateLoad = false;
      entered.complete();
      await gate.future;
    }
    return super.load(activityId: activityId, segmentId: segmentId);
  }

  @override
  Future<TranscriptDocument> saveOriginal(TranscriptDocument document) async {
    if (gateSave) {
      gateSave = false;
      saveEntered.complete();
      await saveGate.future;
    }
    return super.saveOriginal(document);
  }
}

void main() {
  late Directory directory;
  late _Models models;
  late _Engine engine;
  late TranscriptionController controller;
  var held = false;
  var created = 0;
  const source = TranscriptionSource(
    activityId: 'activity',
    segmentId: 'segment',
    audioPath: 'original.m4a',
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'attenlume-transcript-controller-',
    );
    models = _Models();
    engine = _Engine();
    held = false;
    created = 0;
    controller = TranscriptionController(
      models: models,
      store: TranscriptStore(directory),
      createEngine: () {
        created++;
        return engine;
      },
      writeEnabled: (_) async {},
      recordingHeld: () => held,
    );
  });
  tearDown(() async {
    await controller.cancel();
    controller.dispose();
    await directory.delete(recursive: true);
  });

  test('FR-TRN-01 opening or enabling never downloads a model or creates an engine', () async {
    await controller.refresh();
    expect(controller.enabled, isFalse);
    await controller.install();
    await controller.transcribe([source]);
    await controller.setEnabled(true);
    expect(models.downloads, 0);
    expect(created, 0);
  });

  test('FR-TRN-03 explicit install alone never starts inference', () async {
    await controller.setEnabled(true);
    await controller.install();
    expect(models.downloads, 1);
    expect(controller.installed, isTrue);
    expect(created, 0);
  });

  test(
    'P2-14 FR-TRN-08 misheard names become corrections; machine text kept',
    () async {
      await controller.setEnabled(true);
      await controller.install();
      engine.text = 'Welcome to SamlyTix Data Services';
      await controller.transcribe([
        const TranscriptionSource(
          activityId: 'activity',
          segmentId: 'segment',
          audioPath: 'original.m4a',
          hint: 'Samlytics Conference 2026.',
        ),
      ]);
      await controller.transcribe([
        const TranscriptionSource(
          activityId: 'activity',
          segmentId: 'second',
          audioPath: 'second.m4a',
        ),
      ]);
      final store = TranscriptStore(directory);
      final hinted = (await store.load(
        activityId: 'activity',
        segmentId: 'segment',
      )).document!;
      expect(
        hinted.machineSpans.single.text,
        'Welcome to SamlyTix Data Services',
      );
      expect(hinted.corrections, {0: 'Welcome to Samlytics Data Services'});
      final plain = (await store.load(
        activityId: 'activity',
        segmentId: 'second',
      )).document!;
      expect(plain.corrections, isEmpty);
    },
  );

  test('P2-14 a failed name-fix write still shows the heard text', () async {
    final failing = _FailingCorrectionsStore(directory);
    final local = TranscriptionController(
      models: models,
      store: failing,
      createEngine: () => engine,
      writeEnabled: (_) async {},
      recordingHeld: () => false,
    );
    addTearDown(local.dispose);
    await local.setEnabled(true);
    await local.install();
    engine.text = 'Welcome to SamlyTix';
    await local.transcribe([
      const TranscriptionSource(
        activityId: 'activity',
        segmentId: 'segment',
        audioPath: 'original.m4a',
        hint: 'Samlytics Conference 2026.',
      ),
    ]);
    expect(failing.attempts, 1);
    expect(
      local.documents.single.machineSpans.single.text,
      'Welcome to SamlyTix',
    );
    expect(local.documents.single.corrections, isEmpty);
    expect(local.message, contains('session names could not be corrected'));
  });

  test('FR-TRN-04 active recording blocks after-recording work', () async {
    await controller.setEnabled(true);
    await controller.install();
    held = true;
    await controller.transcribe([source]);
    expect(created, 0);
    expect(controller.message, contains('Save the current recording'));
  });

  test(
    'FR-TRN-06 Off cancels worker and preserves completed saved text',
    () async {
      await controller.setEnabled(true);
      await controller.install();
      await controller.transcribe([source]);
      expect(engine.disposals, 1);
      engine.gate = Completer<List<TranscriptSpan>>();
      final job = controller.transcribe([
        const TranscriptionSource(
          activityId: 'activity',
          segmentId: 'second',
          audioPath: 'second.m4a',
        ),
      ]);
      while (created < 2) {
        await Future<void>.delayed(Duration.zero);
      }
      await controller.setEnabled(false);
      await job;
      expect(engine.cancellations, 1);
      expect(controller.busy, isFalse);
      final saved = await controller.store.load(
        activityId: 'activity',
        segmentId: 'segment',
      );
      expect(
        saved.document?.machineSpans.single.text,
        'Samlytics Data Services',
      );
    },
  );

  test(
    'FR-TRN-07 model removal keeps original text and separate corrections',
    () async {
      await controller.setEnabled(true);
      await controller.install();
      await controller.transcribe([source]);
      await controller.correct(controller.documents.single, 0, 'Reviewed text');
      await controller.removeModel();
      expect(controller.enabled, isFalse);
      expect(models.removals, 1);
      final saved = await controller.store.load(
        activityId: 'activity',
        segmentId: 'segment',
      );
      expect(
        saved.document?.machineSpans.single.text,
        'Samlytics Data Services',
      );
      expect(saved.document?.textAt(0), 'Reviewed text');
    },
  );

  test('P2-15 FR-TRN-03 a failed part does not stop the others; the '
      'message names it and a retry redoes only that part', () async {
    await controller.setEnabled(true);
    await controller.install();
    final parts = [
      for (var i = 0; i < 3; i++)
        TranscriptionSource(
          activityId: 'activity',
          segmentId: 'segment-$i',
          audioPath: 'part-$i.m4a',
          offset: Duration(minutes: 10 * i),
        ),
    ];
    engine.failing.add('part-1.m4a');

    await controller.transcribe(parts);

    expect(engine.heard, ['part-0.m4a', 'part-1.m4a', 'part-2.m4a']);
    expect(controller.documents.map((d) => d.segmentId), [
      'segment-0',
      'segment-2',
    ]);
    expect(controller.message, contains('2 of 3 parts'));
    expect(controller.message, contains('Part 2 could not be transcribed'));
    expect(controller.busy, isFalse);

    engine.failing.clear();
    engine.heard.clear();
    await controller.transcribe(parts);
    expect(engine.heard, ['part-1.m4a'], reason: 'saved parts are reused');
    expect(controller.documents.length, 3);
    expect(controller.message, startsWith('Transcript saved.'));
  });

  test('P2-15 a silent part is not counted as saved (Codex round 1)', () async {
    await controller.setEnabled(true);
    await controller.install();
    final parts = [
      for (var i = 0; i < 3; i++)
        TranscriptionSource(
          activityId: 'activity',
          segmentId: 'segment-$i',
          audioPath: 'part-$i.m4a',
        ),
    ];
    engine.silent.add('part-0.m4a');
    engine.failing.add('part-1.m4a');
    await controller.transcribe(parts.take(2).toList());
    expect(controller.documents, isEmpty);
    expect(controller.message, contains('could not finish'));

    await controller.transcribe(parts);
    expect(controller.documents.map((d) => d.segmentId), ['segment-2']);
    expect(controller.message, contains('saved for 1 of 3 parts'));
  });

  test('P2-15 an unreadable saved part is kept and not offered as a retry '
      '(Codex round 3)', () async {
    await controller.setEnabled(true);
    await controller.install();
    final parts = [
      for (var i = 0; i < 2; i++)
        TranscriptionSource(
          activityId: 'activity',
          segmentId: 'segment-$i',
          audioPath: 'part-$i.m4a',
        ),
    ];
    final damaged = File(
      '${directory.path}/transcripts-v1/activity/segment-1.json',
    )..parent.createSync(recursive: true);
    damaged.writeAsStringSync('not json');

    await controller.transcribe(parts);

    expect(engine.heard, ['part-0.m4a']);
    expect(controller.message, contains('saved for 1 of 2 parts'));
    expect(
      controller.message,
      contains('Part 2 already has saved text that could not be read'),
    );
    expect(controller.message, isNot(contains('retry')));
    expect(damaged.readAsStringSync(), 'not json');
  });

  test('P2-15 every part failing keeps the general failure message', () async {
    await controller.setEnabled(true);
    await controller.install();
    engine.failing.add(source.audioPath);
    await controller.transcribe([source]);
    expect(controller.message, contains('could not finish'));
    expect(controller.documents, isEmpty);
  });

  test('FR-TRN-08 retry uses saved output without overwriting original or repeating inference', () async {
    await controller.setEnabled(true);
    await controller.install();
    await controller.transcribe([source]);
    await controller.transcribe([source]);
    expect(created, 1);
    expect(
      controller.documents.single.machineSpans.single.text,
      'Samlytics Data Services',
    );
  });
  void replaceController({
    TranscriptStore? store,
    Future<void> Function(bool)? write,
  }) {
    controller.dispose();
    controller = TranscriptionController(
      models: models,
      store: store ?? TranscriptStore(directory),
      createEngine: () {
        created++;
        return engine;
      },
      writeEnabled: write ?? (_) async {},
      recordingHeld: () => held,
      enabled: true,
    )..installed = true;
    models.installed = true;
  }

  test('FR-TRN-06 Off refuses work synchronously while its setting write is pending', () async {
    final writeGate = Completer<void>();
    replaceController(write: (_) => writeGate.future);
    final off = controller.setEnabled(false);
    expect(controller.enabled, isFalse);
    await controller.transcribe([source]);
    await controller.install();
    expect(created, 0);
    expect(models.downloads, 0);
    writeGate.complete();
    await off;
  });

  test('FR-TRN-06 rapid toggles persist in intent order and refuse jobs until settled', () async {
    final gate = Completer<void>();
    final writes = <bool>[];
    replaceController(
      write: (value) async {
        writes.add(value);
        if (!value) await gate.future;
      },
    );
    final off = controller.setEnabled(false);
    final on = controller.setEnabled(true);
    expect(controller.enabled, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(writes, [false]);
    await controller.transcribe([source]);
    expect(created, 0);
    gate.complete();
    await Future.wait([off, on]);
    expect(writes, [false, true]);
    expect(controller.enabled, isTrue);
    await controller.transcribe([source]);
    expect(created, 1);
  });

  for (final stopByOff in [true, false]) {
    test(
      'FR-TRN-04 inference cannot start after ${stopByOff ? 'Off' : 'recording'} arrives during transcript disk read',
      () async {
        final store = _GatedStore(directory)..gateLoad = true;
        replaceController(store: store);
        final job = controller.transcribe([source]);
        await store.entered.future;
        final stop = stopByOff
            ? controller.setEnabled(false)
            : Future<void>.value();
        if (!stopByOff) held = true;
        store.gate.complete();
        await Future.wait([job, stop]);
        expect(created, 0);
        expect(controller.busy, isFalse);
        expect(controller.message, contains('Stopped'));
      },
    );
  }

  test('FR-TRN-06 engine cancellation is immediate even when model cancellation waits', () async {
    replaceController();
    engine.gate = Completer<List<TranscriptSpan>>();
    final job = controller.transcribe([source]);
    while (created == 0) {
      await Future<void>.delayed(Duration.zero);
    }
    final gate = models.cancelGate = Completer<void>();
    final stopped = controller.setEnabled(false);
    expect(engine.cancellations, 1);
    await controller.transcribe([source]);
    expect(created, 1);
    gate.complete();
    await Future.wait([job, stopped]);
    expect(engine.disposals, 1);
  });

  test(
    'FR-TRN-06 model cancellation failure still cancels/releases the engine',
    () async {
      replaceController();
      engine.gate = Completer<List<TranscriptSpan>>();
      final job = controller.transcribe([source]);
      while (created == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      models.failCancel = true;
      await expectLater(controller.cancel(), throwsStateError);
      await job;
      expect(engine.cancellations, 1);
      expect(engine.disposals, 1);
      models.failCancel = false;
    },
  );

  test('FR-TRN-06 Off during a completed text write retains visible durable output', () async {
    final store = _GatedStore(directory)..gateSave = true;
    replaceController(store: store);
    final job = controller.transcribe([source]);
    await store.saveEntered.future;
    final stopped = controller.setEnabled(false);
    store.saveGate.complete();
    await Future.wait([job, stopped]);
    expect(controller.documents.single.segmentId, 'segment');
    expect(
      (await store.load(activityId: 'activity', segmentId: 'segment')).state,
      TranscriptLoadState.ready,
    );
    expect(controller.enabled, isFalse);
  });

  test('FR-TRN-08 history survives new jobs and reloads in activity timestamp order', () async {
    replaceController();
    TranscriptDocument doc(String id, int seconds) => TranscriptDocument(
      activityId: 'activity',
      segmentId: id,
      segmentOffset: Duration(seconds: seconds),
      createdAt: DateTime.utc(2026),
      machineSpans: [
        TranscriptSpan(
          start: Duration.zero,
          end: const Duration(seconds: 1),
          text: 'Saved text',
        ),
      ],
    );
    await controller.store.saveOriginal(doc('a-later', 20));
    await controller.store.saveOriginal(doc('z-earlier', 0));
    await controller.refresh();
    expect(controller.documents.map((d) => d.segmentId), [
      'z-earlier',
      'a-later',
    ]);
    await controller.transcribe([
      const TranscriptionSource(
        activityId: 'activity',
        segmentId: 'middle',
        audioPath: 'synthetic.m4a',
        offset: Duration(seconds: 10),
      ),
    ]);
    expect(controller.documents.map((d) => d.segmentId), [
      'z-earlier',
      'middle',
      'a-later',
    ]);
    await controller.refresh();
    expect(controller.documents.map((d) => d.segmentId), [
      'z-earlier',
      'middle',
      'a-later',
    ]);
  });

  test('FR-TRN-08 concurrent corrections merge latest saved maps instead of stale UI snapshots', () async {
    replaceController();
    final doc = TranscriptDocument(
      activityId: 'activity',
      segmentId: 'segment',
      createdAt: DateTime.utc(2026),
      machineSpans: [
        for (var i = 0; i < 2; i++)
          TranscriptSpan(
            start: Duration(seconds: i),
            end: Duration(seconds: i + 1),
            text: 'Machine $i',
          ),
      ],
    );
    await controller.store.saveOriginal(doc);
    await controller.refresh();
    final stale = controller.documents.single;
    await Future.wait([
      controller.correct(stale, 0, 'First edit'),
      controller.correct(stale, 1, 'Second edit'),
    ]);
    expect(controller.documents.single.corrections, {
      0: 'First edit',
      1: 'Second edit',
    });
    expect(
      (await controller.store.load(
        activityId: 'activity',
        segmentId: 'segment',
      )).document!.corrections,
      {0: 'First edit', 1: 'Second edit'},
    );
    expect(controller.documents.single.machineSpans.first.text, 'Machine 0');
  });

  test('P2-15 a failed name fix is still reported when another part fails '
      '(Codex round 5)', () async {
    replaceController(store: _FailingCorrectionsStore(directory));
    final parts = [
      for (var i = 0; i < 2; i++)
        TranscriptionSource(
          activityId: 'activity',
          segmentId: 'segment-$i',
          audioPath: 'part-$i.m4a',
          hint: 'Samlytics',
        ),
    ];
    engine.text = 'SamlyTix Data Services';
    engine.failing.add('part-1.m4a');

    await controller.transcribe(parts);

    expect(controller.message, contains('saved for 1 of 2 parts'));
    expect(controller.message, contains('Part 2 could not be transcribed'));
    expect(controller.message, contains('names could not be corrected'));
  });
}
