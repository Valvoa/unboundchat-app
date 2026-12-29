// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/platform/render_mode_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.marko.unboundchat/render_mode');
  var reads = 0;

  setUp(() {
    reads = 0;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'setMode') return null;
          reads++;
          expect(call.method, 'getActiveMode');
          return 'texture';
        });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<AppLogger> makeLogger() async {
    final dir = await Directory('build').createTemp('render-mode-log-');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/app_logs.txt').create();
    return AppLogger.forTesting(logFile: file);
  }

  test(
    'export contains active mode once, even with concurrent observers',
    () async {
      final logger = await makeLogger();
      final service = RenderModeChannel();
      await Future.wait([
        service.observeActiveMode(logger),
        service.observeActiveMode(logger),
      ]);
      await service.write(AndroidRenderMode.surface);
      await service.observeActiveMode(logger);
      await logger.waitForPendingWrites();
      final content = await logger.getLogContent();
      expect(
        'event=performance.render_mode.observed'.allMatches(content),
        hasLength(1),
      );
      expect(content, contains('renderMode=texture'));
      expect(reads, 1);
    },
  );

  test('does not query an Android channel on other platforms', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await RenderModeChannel().observeActiveMode(await makeLogger());
    expect(reads, 0);
  });
}
