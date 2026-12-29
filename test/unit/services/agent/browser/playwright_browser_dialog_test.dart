// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_process.dart';

void main() {
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  test(
    'Linux dialog_pending maps to the shared blocked error and keeps the channel',
    () async {
      final root = await Directory(
        '${Directory.current.path}/.dart_tool',
      ).createTemp('browser-dialog-');
      final browser = PlaywrightBrowserProcess(
        paths: PlaywrightBrowserPaths(
          node: node!,
          driver: File(
            'linux/browser/test/fixtures/dialog_pending_peer.mjs',
          ).absolute.path,
          namespaceLauncher: Platform.environment['UNBOUND_TEST_LAUNCHER'],
          chromium: '/unused-in-protocol-fixture',
        ),
        ownerDirectory: () async => Directory('${root.path}/native-owners'),
        authorize: (_, {required navigation}) async => 'blocked_url_host',
      );
      addTearDown(() async {
        await browser.close();
        await root.delete(recursive: true);
      });
      await expectLater(
        browser.request('axSnapshot'),
        throwsA(
          isA<BrowserSessionException>()
              .having((error) => error.errorType, 'type', 'dialog_pending')
              .having((error) => error.errorCode, 'code', 'dialog_pending')
              .having(
                (error) => error.status,
                'status',
                BrowserNavigationStatus.blocked,
              ),
        ),
      );
      expect(await browser.request('echo', {'stillOpen': true}), {
        'stillOpen': true,
      });
    },
    skip: !Platform.isLinux || node == null,
  );
}
