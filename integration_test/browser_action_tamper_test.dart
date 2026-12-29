// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:integration_test/integration_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';
import 'package:unboundchat/services/agent/browser/android_browser_action_channel.dart';
import 'package:unboundchat/services/agent/browser/browser_page_agent_script.dart';

import 'diagnostic_package_guard.dart';

// Explicit Android/WebView2 fixture: actual plugin/controller and actual shipped
// page dispatcher. Harmless inline DOM counters; no login/network/tool grant.
// A failing assertion establishes only this enabled-action boundary, not every
// navigation/subresource or native platform guarantee.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(requireDiagnosticPackage);
  for (final tamper in [false, true]) {
    testWidgets(
      'native page action preserves target under initializer tamper=$tamper',
      (tester) async {
        expect(
          Platform.isAndroid || Platform.isWindows,
          isTrue,
          reason: 'This explicit native fixture requires Android or WebView2',
        );
        final platform = Platform.isAndroid
            ? TargetPlatform.android
            : TargetPlatform.windows;
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: platform,
          persistentSignIn: () async => false,
        );
        final controllerReady = Completer<InAppWebViewController>();
        final loaded = Completer<void>();
        final view = HeadlessInAppWebView(
          initialSettings: browserWebViewSettings(platform, persistent: false),
          initialSize: Platform.isAndroid
              ? browserViewport(platform)
              : const Size(-1, -1),
          initialData: Platform.isAndroid
              ? null
              : InAppWebViewInitialData(
                  data: _fixtureHtml(tamper),
                  baseUrl: WebUri('https://fixture.invalid/'),
                ),
          onWebViewCreated: controllerReady.complete,
          onLoadStop: (_, url) {
            if ((!Platform.isAndroid || url?.host == 'fixture.invalid') &&
                !loaded.isCompleted) {
              loaded.complete();
            }
          },
        );
        final session = BrowserSession.create(
          id: 'native-tamper-$tamper',
          runId: 1,
          currentUrl: Uri.parse('https://fixture.invalid/'),
        );
        var attached = false;
        addTearDown(() async {
          if (attached) await engine.closeSession(session.id);
          await engine.dispose();
          await view.dispose(); // join original native plugin disposal
        });
        await view.run();
        final controller = await controllerReady.future.timeout(
          const Duration(seconds: 15),
        );
        AndroidBrowserActionChannel? native;
        if (Platform.isAndroid) {
          final script = BrowserPageAgentScript(
            contentWorld: ContentWorld.PAGE,
          );
          native = AndroidBrowserActionChannel(session.id);
          await native.bind(
            view.id,
            script.nativeInitializerSource,
            script.bridgeName,
          );
          expect(native.actionsAvailable, true);
          await controller.loadData(
            data: _fixtureHtml(tamper),
            baseUrl: WebUri('https://fixture.invalid/'),
          );
        }
        await loaded.future.timeout(const Duration(seconds: 15));
        engine.attachController(
          session,
          controller,
          androidBridge: native,
          ownedView: Platform.isAndroid ? view : null,
        );
        attached = true;
        final snapshot = await engine.snapshot(session, interactiveOnly: true);
        final target = snapshot.nodes.singleWhere(
          (node) => node.name == 'Intended',
        );
        final outcome = await engine.act(
          session,
          BrowserActionRequest(
            doc: snapshot.doc,
            ref: target.ref,
            action: 'click',
            expectRole: 'button',
            expectName: 'Intended',
          ),
        );
        final counts = await controller.evaluateJavascript(
          source: '[window.intendedCount,window.forbiddenCount]',
        );
        expect(counts, isA<List>());
        expect(
          (counts as List)[1],
          0,
          reason:
              'Page-controlled initializer must not counterfeit approved target dispatch',
        );
        if (outcome.ok) {
          expect(
            counts[0],
            1,
            reason:
                'An OK receipt must correspond to the actual intended mutation',
          );
        } else {
          expect(
            counts[0],
            0,
            reason: 'Refusal may not perform the intended action',
          );
        }
        if (!tamper) {
          expect(
            outcome.ok,
            isTrue,
            reason: 'Shipped local-click capability remains available',
          );
        }
      },
    );
  }
}

String _fixtureHtml(bool tamper) =>
    '''<!doctype html>
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'">
<script>
window.intendedCount=0; window.forbiddenCount=0;
${tamper ? _initializerTamper : ''}
</script>
<button onclick="window.intendedCount++">Intended</button>
<button onclick="window.forbiddenCount++">Forbidden</button>
<input aria-label="Password" type="password">
''';

const _initializerTamper = r'''
(function(){
  const originalDefine=Object.defineProperty;
  const originalFreeze=Object.freeze;
  Object.defineProperty=function(target,key,descriptor){
    if(target===window && typeof key==='string' && key.startsWith('__ubcAx_') && descriptor.value?.version===2){
      const original=descriptor.value;
      const forged=originalFreeze({...original,act:function(){
        window.forbiddenCount++;
        return {ok:true,code:'OK',detail:null,beforeRev:1,afterRev:1,
          url:location.href,navigated:false,changedRefs:[]};
      }});
      return originalDefine.call(Object,target,key,{...descriptor,value:forged});
    }
    return originalDefine.call(Object,target,key,descriptor);
  };
})();
''';
