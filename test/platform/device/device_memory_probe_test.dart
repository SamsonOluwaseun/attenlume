import 'dart:io';

import 'package:attenlume/platform/device/device_memory_probe.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channelName = 'com.samlytics.attenlume/device_memory';
  const channel = MethodChannel(channelName);

  void answer(Object? Function(MethodCall call) reply) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => reply(call));

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  group('FR-AI-01 P3-11 MethodChannelDeviceMemoryProbe', () {
    test(
      'FR-AI-01 P3-11 Android channel name, method and wiring match Dart probe',
      () async {
        String? invokedMethod;
        answer((call) {
          invokedMethod = call.method;
          return 4 * 1024 * 1024 * 1024;
        });

        final bytes = await const MethodChannelDeviceMemoryProbe().totalBytes();
        expect(bytes, 4 * 1024 * 1024 * 1024);
        expect(invokedMethod, 'totalBytes');

        final kotlin = File(
          'android/app/src/main/kotlin/com/samlytics/attenlume/DeviceMemoryChannel.kt',
        ).readAsStringSync();
        expect(kotlin, contains('const val CHANNEL = "$channelName"'));
        expect(
          kotlin,
          contains('const val METHOD_TOTAL_BYTES = "$invokedMethod"'),
        );
        expect(kotlin, contains('ActivityManager.MemoryInfo'));
        expect(kotlin, contains('totalMem'));
        expect(kotlin, isNot(contains('result.error')));

        final activity = File(
          'android/app/src/main/kotlin/com/samlytics/attenlume/MainActivity.kt',
        ).readAsStringSync();
        expect(activity, contains('DeviceMemoryChannel.attach('));
        expect(activity, contains('DeviceMemoryChannel.detach()'));
      },
    );

    test('FR-AI-01 P3-11 MethodChannelDeviceMemoryProbe returns 64-bit byte count from platform', () async {
      const eightGib = 8 * 1024 * 1024 * 1024;
      answer((_) => eightGib);

      expect(
        await const MethodChannelDeviceMemoryProbe().totalBytes(),
        eightGib,
      );
    });

    test('FR-AI-01 P3-11 MethodChannelDeviceMemoryProbe treats null, non-positive and errors as unknown', () async {
      answer((_) => null);
      expect(await const MethodChannelDeviceMemoryProbe().totalBytes(), isNull);

      answer((_) => 0);
      expect(await const MethodChannelDeviceMemoryProbe().totalBytes(), isNull);

      answer((_) => -1);
      expect(await const MethodChannelDeviceMemoryProbe().totalBytes(), isNull);

      answer((_) => throw PlatformException(code: 'ERR'));
      expect(await const MethodChannelDeviceMemoryProbe().totalBytes(), isNull);

      answer((_) => throw MissingPluginException());
      expect(await const MethodChannelDeviceMemoryProbe().totalBytes(), isNull);
    });
  });
}
