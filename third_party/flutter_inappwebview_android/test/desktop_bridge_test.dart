import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_inappwebview_android/src/in_app_webview/in_app_webview_controller.dart';
import 'package:flutter_inappwebview_platform_interface/flutter_inappwebview_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('sensitive handlers never format arguments for plugin logs', () async {
    final previous = PlatformInAppWebViewController.debugLoggingSettings;
    PlatformInAppWebViewController.debugLoggingSettings = DebugLoggingSettings(
      enabled: true,
      usePrint: true,
    );
    addTearDown(() {
      PlatformInAppWebViewController.debugLoggingSettings = previous;
    });
    final controller = AndroidInAppWebViewController(
      const PlatformInAppWebViewControllerCreationParams(id: 'privacy-test'),
    );
    final printed = <String>[];
    const privatePayload = 'cHJpdmF0ZS1wYXNzd29yZC1rZXlz';
    await runZoned(
      () async {
        for (final name in ['desktopRfb', 'desktopStatus', 'ordinaryHandler']) {
          controller.addJavaScriptHandler(
            handlerName: name,
            callback: (args) => args.single == privatePayload,
          );
          expect(
            await controller.handleMethod(
              MethodCall('onCallJsHandler', {
                'handlerName': name,
                'args': jsonEncode([privatePayload]),
              }),
            ),
            'true',
          );
          if (name != 'ordinaryHandler') expect(printed, isEmpty);
        }
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => printed.add(line),
      ),
    );
    // The control proves logging was enabled and the real dispatch was reached.
    expect(printed.single, contains('ordinaryHandler'));
    expect(printed.single, contains(privatePayload));
  });

  test('sensitive callback errors use only a fixed error code', () async {
    final controller = AndroidInAppWebViewController(
      const PlatformInAppWebViewControllerCreationParams(id: 'failure-test'),
    );
    controller.addJavaScriptHandler(
      handlerName: 'desktopRfb',
      callback: (args) => throw StateError(args.single as String),
    );
    await expectLater(
      controller.handleMethod(
        const MethodCall('onCallJsHandler', {
          'handlerName': 'desktopRfb',
          'args': '["private-password-keys"]',
        }),
      ),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'safe code',
          'Exception: desktop_bridge_callback_failed',
        ),
      ),
    );
  });

  test('malformed sensitive JSON cannot leak its source in platform errors',
      () async {
    final controller = AndroidInAppWebViewController(
      const PlatformInAppWebViewControllerCreationParams(id: 'json-test'),
    );
    await expectLater(
      controller.handleMethod(
        const MethodCall('onCallJsHandler', {
          'handlerName': 'desktopRfb',
          'args': 'private-password-keys',
        }),
      ),
      throwsA(isA<Exception>().having(
        (error) => error.toString(),
        'safe code',
        'Exception: desktop_bridge_invalid_json',
      )),
    );
  });

  test('native entry bounds size and calls before queueing or parsing', () {
    final result = Process.runSync('python3', [
      if (Directory('third_party/flutter_inappwebview_android').existsSync())
        'third_party/flutter_inappwebview_android/test/native_bridge_test.py'
      else
        'test/native_bridge_test.py',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(result.stdout, contains('NATIVE_BRIDGE PASS'));
  });
}
