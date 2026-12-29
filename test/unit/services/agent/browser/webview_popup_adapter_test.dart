// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_tab.dart';
import 'package:unboundchat/services/agent/browser/browser_tab_controller.dart';
import 'package:unboundchat/services/agent/browser/webview_popup_adapter.dart';

class _Host implements WebViewPopupHost<Object> {
  _Host({this.nativeChildSetupBeforeFirstLoad = false});
  final bool nativeChildSetupBeforeFirstLoad;
  final calls = <String>[];
  final loaded = <Uri>[];
  WebViewChildSetup? preparedSetup;
  final child = Object();
  Completer<void>? preparation;
  bool failPreparation = false;
  @override
  Object createPausedChild({int? windowId}) => child;
  @override
  Future<void> prepareChild(
    Object child,
    WebViewChildSetup setup, {
    int? windowId,
  }) async {
    preparedSetup = setup;
    calls.add('prepare:$windowId');
    if (failPreparation) throw StateError('native preparation failed');
    if (preparation case final pending?) await pending.future;
  }

  @override
  Future<void> adoptChild(Object child, int windowId) async {
    expect(child, same(this.child));
    calls.add('adopt:$windowId');
  }

  @override
  Future<void> loadChild(Object child, Uri url) async {
    calls.add('load');
    loaded.add(url);
  }
}

void main() {
  WebViewChildSetup setup({bool block = false}) => WebViewChildSetup(
    contentWorld: ContentWorld.world(name: 'private'),
    settings: InAppWebViewSettings(),
    scripts: [],
    navigationBlockError: (_, {required isMainFrame}) async =>
        block ? 'denied' : null,
    shouldBlockResource: (_) async => block,
  );

  test('SF5 explicit tabs load the checked URI', () async {
    final tabs = BrowserTabController<Object>(
      runId: 1,
      sessionId: 'session',
      closePage: (_) async {},
    );
    final host = _Host();
    final adapter = WebViewPopupAdapter(
      tabs: tabs,
      host: host,
      platform: TargetPlatform.android,
      setup: setup(),
    );
    await adapter.openOwned(
      Uri.parse('HTTPS://Example.com:443/a?keep=yes#frag'),
    );
    expect(host.loaded.single.toString(), 'https://example.com/a?keep=yes');
  });

  test('SF6 audited platform versions match the lockfile', () {
    final lock = File('pubspec.lock').readAsStringSync();
    for (final platform in [
      TargetPlatform.android,
      TargetPlatform.windows,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
    ]) {
      final support = WebViewPopupSupport.installed(platform);
      final split = support.package.lastIndexOf('-');
      final name = support.package.substring(0, split);
      final version = support.package.substring(split + 1);
      expect(lock, contains('  $name:\n'));
      final block = lock
          .split('  $name:\n')
          .last
          .split(RegExp(r'\n  [a-z][a-z0-9_]*:\n'))
          .first;
      expect(block, contains('    version: "$version"'));
      expect(support.nativeChildSetupBeforeFirstLoad, isFalse);
      expect(support.setupLimit, isNotEmpty);
    }
  });

  test(
    'explicit tab uses a guarded blank view even without native adoption',
    () async {
      final tabs = BrowserTabController<Object>(
        runId: 1,
        sessionId: 'session',
        closePage: (_) async {},
      );
      final host = _Host();
      final adapter = WebViewPopupAdapter(
        tabs: tabs,
        host: host,
        platform: TargetPlatform.android,
        setup: setup(),
      );
      final tab = await adapter.openOwned(Uri.parse('https://example.com/'));
      expect(tabs.pageFor(tab.id), same(host.child));
      expect(host.calls, ['prepare:null', 'load']);
    },
  );

  test(
    'URL/DNS refusal allocates no child and cannot replay in parent',
    () async {
      final tabs = BrowserTabController<Object>(
        runId: 1,
        sessionId: 'session',
        closePage: (_) async {},
      );
      final host = _Host();
      final adapter = WebViewPopupAdapter(
        tabs: tabs,
        host: host,
        platform: TargetPlatform.android,
        setup: setup(block: true),
      );
      for (final url in ['https://example.com/', 'file:///private']) {
        await expectLater(
          adapter.openOwned(Uri.parse(url)),
          throwsA(
            isA<BrowserTabException>().having(
              (error) => error.fault,
              'fault',
              BrowserTabFault.blockedUrl,
            ),
          ),
        );
      }
      expect(host.calls, isEmpty);
      expect(tabs.list(), isEmpty);
    },
  );

  test(
    'Stop during preparation fences first load and owns exact child close',
    () async {
      final closed = <Object>[];
      final host = _Host()..preparation = Completer<void>();
      final tabs = BrowserTabController<Object>(
        runId: 1,
        sessionId: 'session',
        closePage: (child) async {
          closed.add(child);
          await host.preparation!.future;
        },
      );
      final adapter = WebViewPopupAdapter(
        tabs: tabs,
        host: host,
        platform: TargetPlatform.android,
        setup: setup(),
      );
      final opened = adapter.openOwned(Uri.parse('https://example.com/'));
      final refused = expectLater(
        opened,
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.retired,
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final stopping = tabs.closeAll();
      expect(tabs.cleanupDebt.values.single, same(host.child));
      host.preparation!.complete();
      await stopping;
      await refused;
      expect(host.calls, ['prepare:null']);
      expect(closed, [host.child]);
      expect(tabs.cleanupDebt, isEmpty);
    },
  );

  test('failed preparation keeps close debt and both errors visible', () async {
    final host = _Host(nativeChildSetupBeforeFirstLoad: true)
      ..failPreparation = true;
    final tabs = BrowserTabController<Object>(
      runId: 1,
      sessionId: 'session',
      closePage: (_) async {
        throw StateError('native close failed');
      },
    );
    final parent = tabs.admit(Object());
    final adapter = WebViewPopupAdapter(
      tabs: tabs,
      host: host,
      platform: TargetPlatform.windows,
      setup: setup(),
    );
    await expectLater(
      adapter.openOwned(Uri.parse('https://example.com/')),
      throwsA(
        isA<WebViewPopupSetupException>()
            .having((error) => error.setupFailure, 'setup', isA<StateError>())
            .having(
              (error) => error.cleanupFailure,
              'cleanup',
              isA<StateError>(),
            ),
      ),
    );
    expect(tabs.cleanupDebt.values.single, same(host.child));
    expect(tabs.list().single.id, parent.id);
    expect(host.calls, ['prepare:null']);
  });

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.windows,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
  ]) {
    test(
      '$platform native child without pre-load barrier is a typed limit',
      () async {
        final tabs = BrowserTabController<Object>(
          runId: 1,
          sessionId: 'session',
          closePage: (_) async {},
        );
        final parent = tabs.admit(Object());
        final host = _Host();
        final adapter = WebViewPopupAdapter(
          tabs: tabs,
          host: host,
          platform: platform,
          setup: WebViewChildSetup(
            contentWorld: ContentWorld.world(name: 'private'),
            settings: InAppWebViewSettings(),
            scripts: [],
            navigationBlockError: (_, {required isMainFrame}) async => null,
            shouldBlockResource: (_) async => false,
          ),
        );
        expect(WebViewPopupSupport.installed(platform).nativeAdoption, isTrue);
        await expectLater(
          adapter.openNative(windowId: 42, openerId: parent.id),
          throwsA(
            isA<BrowserTabException>().having(
              (error) => error.fault,
              'fault',
              BrowserTabFault.childSetupUnavailable,
            ),
          ),
        );
        expect(host.calls, isEmpty);
        expect(tabs.list().single.id, parent.id);
      },
    );
  }

  test('SF6 a host claim cannot override the audited native limit', () async {
    final tabs = BrowserTabController<Object>(
      runId: 1,
      sessionId: 'session',
      closePage: (_) async {},
    );
    final parent = tabs.admit(Object());
    final host = _Host(nativeChildSetupBeforeFirstLoad: true);
    final adapter = WebViewPopupAdapter(
      tabs: tabs,
      host: host,
      platform: TargetPlatform.iOS,
      setup: setup(),
    );
    await expectLater(
      adapter.openNative(windowId: 42, openerId: parent.id),
      throwsA(
        isA<BrowserTabException>().having(
          (e) => e.fault,
          'fault',
          BrowserTabFault.childSetupUnavailable,
        ),
      ),
    );
    expect(host.calls, isEmpty);
  });

  test('owned view installs parent setup before first load', () async {
    final tabs = BrowserTabController<Object>(
      runId: 1,
      sessionId: 'session',
      closePage: (_) async {},
    );
    final parent = tabs.admit(Object());
    final host = _Host(nativeChildSetupBeforeFirstLoad: true);
    final world = ContentWorld.world(name: 'private');
    final script = UserScript(
      source: '/* fixture */',
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
      contentWorld: world,
    );
    final setup = WebViewChildSetup(
      contentWorld: world,
      settings: InAppWebViewSettings(
        incognito: true,
        useShouldOverrideUrlLoading: true,
      ),
      scripts: [script],
      navigationBlockError: (_, {required isMainFrame}) async => null,
      shouldBlockResource: (_) async => false,
    );
    final adapter = WebViewPopupAdapter(
      tabs: tabs,
      host: host,
      platform: TargetPlatform.windows,
      setup: setup,
    );
    final child = await adapter.openOwned(
      Uri.parse('https://example.com/'),
      activate: false,
    );
    expect(host.calls, ['prepare:null', 'load']);
    expect(host.preparedSetup, same(setup));
    expect(host.preparedSetup!.scripts.single, same(script));
    expect(host.preparedSetup!.settings.incognito, isTrue);
    expect(host.preparedSetup!.settings.useShouldOverrideUrlLoading, isTrue);
    expect(tabs.pageFor(child.id), same(host.child));
    expect(child.openerId, isNull);
    expect(tabs.activeId, parent.id);
    expect(tabs.pageFor(parent.id), isNot(same(host.child)));
  });
}
