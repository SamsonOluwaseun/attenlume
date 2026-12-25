import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'FR-PRI-04 AndroidManifest.xml does not request photo media permissions',
    () {
      final manifestFile = File('android/app/src/main/AndroidManifest.xml');
      expect(manifestFile.existsSync(), isTrue, reason: 'Manifest file exists');

      final content = manifestFile.readAsStringSync();

      // Must not request READ_MEDIA_IMAGES or READ_MEDIA_VISUAL_USER_SELECTED
      // without tools:node="remove".
      final lines = content.split('\n');

      for (final rawLine in lines) {
        final line = rawLine.trim();
        if (!line.startsWith('<uses-permission')) continue;

        if (line.contains('android.permission.READ_MEDIA_IMAGES')) {
          expect(
            line,
            contains('tools:node="remove"'),
            reason: 'READ_MEDIA_IMAGES must have tools:node="remove"',
          );
        }
        if (line.contains(
          'android.permission.READ_MEDIA_VISUAL_USER_SELECTED',
        )) {
          expect(
            line,
            contains('tools:node="remove"'),
            reason:
                'READ_MEDIA_VISUAL_USER_SELECTED must have tools:node="remove"',
          );
        }
        if (line.contains('android.permission.READ_EXTERNAL_STORAGE')) {
          expect(
            line,
            contains('tools:node="remove"'),
            reason: 'READ_EXTERNAL_STORAGE must have tools:node="remove"',
          );
        }
      }

      // Verify tools:node="remove" is explicitly present for media permissions
      expect(
        content,
        contains(
          '<uses-permission android:name="android.permission.READ_MEDIA_IMAGES" tools:node="remove" />',
        ),
      );
      expect(
        content,
        contains(
          '<uses-permission android:name="android.permission.READ_MEDIA_VISUAL_USER_SELECTED" tools:node="remove" />',
        ),
      );
      expect(
        content,
        contains(
          '<uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" tools:node="remove" />',
        ),
      );
    },
  );

  test('P3-05 FR-ACT-08 AndroidManifest.xml uses boot receiver and no exact alarm permissions', () {
    final manifestFile = File('android/app/src/main/AndroidManifest.xml');
    final content = manifestFile.readAsStringSync();

    expect(
      content,
      contains(
        '<uses-permission android:name="android.permission.RECEIVE_BOOT_COMPLETED" />',
      ),
    );
    expect(
      content,
      contains(
        'com.dexterous.flutterlocalnotifications.ScheduledNotificationReceiver',
      ),
    );
    expect(
      content,
      contains(
        'com.dexterous.flutterlocalnotifications.ScheduledNotificationBootReceiver',
      ),
    );
    expect(content, isNot(contains('SCHEDULE_EXACT_ALARM')));
    expect(content, isNot(contains('USE_EXACT_ALARM')));
  });
}
