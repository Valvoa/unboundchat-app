// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/browser/browser_page_script.dart';

void main() {
  test('form effects survive named controls and submitter overrides', () async {
    final result = await Process.run(
      Platform.environment['UNBOUND_TEST_NODE'] ?? 'node',
      ['test/fixtures/browser/form_effect_fixture.mjs'],
    );
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stdout, contains('Form effects: 36 checks passed'));
  });
  group('BrowserPageBridgeScript', () {
    test('uses a non-page content world at document start', () {
      final world = ContentWorld.world(name: 'testIsolatedWorld');
      final bridge = BrowserPageBridgeScript(
        contentWorld: world,
        bridgeName: '__ubcAgent_test',
      );

      expect(bridge.contentWorld.name, 'testIsolatedWorld');
      expect(bridge.initialUserScript.contentWorld.name, 'testIsolatedWorld');
      expect(
        bridge.initialUserScript.injectionTime,
        UserScriptInjectionTime.AT_DOCUMENT_START,
      );
      expect(bridge.initialUserScript.forMainFrameOnly, isTrue);
    });

    test('does not expose the legacy page-controlled bridge name', () {
      final bridge = BrowserPageBridgeScript(
        contentWorld: ContentWorld.PAGE,
        bridgeName: '__ubcAgent_unpredictable',
      );

      expect(bridge.initializerSource, isNot(contains('window.__ubcAgent')));
      expect(
        bridge.initializerSource,
        contains('Object.defineProperty(window'),
      );
      expect(bridge.initializerSource, contains('configurable: false'));
      expect(
        bridge.snapshotCall(maxTextChars: 10, maxElements: 2),
        contains(jsonEncode(bridge.bridgeName)),
      );
    });

    test('generates a distinct bridge name for every session', () {
      final first = BrowserPageBridgeScript(contentWorld: ContentWorld.PAGE);
      final second = BrowserPageBridgeScript(contentWorld: ContentWorld.PAGE);

      expect(first.bridgeName, isNot(second.bridgeName));
      expect(first.bridgeName, matches(RegExp(r'^__ubcAgent_[0-9a-f]{32}$')));
      expect(second.bridgeName, matches(RegExp(r'^__ubcAgent_[0-9a-f]{32}$')));
    });

    test('JSON-encodes page-controlled element ids in every action call', () {
      const hostileId = "e1');window.compromised=true;//";
      final bridge = BrowserPageBridgeScript(
        contentWorld: ContentWorld.PAGE,
        bridgeName: '__ubcAgent_test',
      );
      final encodedId = jsonEncode(hostileId);

      expect(bridge.linkHrefCall(hostileId), contains(encodedId));
      expect(bridge.activateCall(hostileId), contains(encodedId));
      expect(
        bridge.linkHrefCall(hostileId),
        isNot(contains("linkHref('$hostileId')")),
      );
    });

    test('rejects bridge names that could inject script source', () {
      expect(
        () => BrowserPageBridgeScript(
          contentWorld: ContentWorld.PAGE,
          bridgeName: "bad');window.compromised=true;//",
        ),
        throwsArgumentError,
      );
    });
  });
}
