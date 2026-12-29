// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/android_browser_action_channel.dart';
import 'package:unboundchat/services/agent/browser/browser_page_agent_script.dart';
import 'package:unboundchat/services/agent/browser/webview2_browser_actions.dart';
import 'package:unboundchat/services/agent/browser/webview2_page_agent.dart';

class _Cdp {
  final calls = <(String, Map<String, Object?>)>[];
  final promise = Completer<Object?>();
  final evaluated = Completer<void>();
  Object? synchronous;
  bool current = true;

  Future<Object?> send(String method, Map<String, Object?> args) async {
    calls.add((method, args));
    switch (method) {
      case 'Page.getFrameTree':
        return {
          'frameTree': {
            'frame': {'id': 'main'},
          },
        };
      case 'Page.createIsolatedWorld':
        return {'executionContextId': 42};
      case 'Runtime.evaluate':
        if (!evaluated.isCompleted) evaluated.complete();
        if (synchronous != null) return _value(synchronous);
        // CDP serializes an unawaited Promise as a handle, not its final value.
        if (args['awaitPromise'] != true) {
          return {
            'result': {'type': 'object', 'className': 'Promise'},
          };
        }
        return promise.future;
      default:
        throw StateError('Unexpected CDP command');
    }
  }

  WebView2PageAgent reader({Duration deadline = const Duration(seconds: 25)}) =>
      WebView2PageAgent(
        transport: send,
        agent: BrowserPageAgentScript(
          contentWorld: ContentWorld.world(name: 'private-agent'),
          bridgeName: 'testAgent',
        ),
        isCurrent: () => current,
        deadline: deadline,
      );
}

Map<String, Object?> _value(Object? value) => {
  'result': {'value': value},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Windows request deadline stays equal to Android', () {
    expect(
      WebView2PageAgent.requestDeadline,
      AndroidBrowserActionChannel('deadline-check').deadline,
    );
  });

  testWidgets('a six-second Promise is not cut off at five seconds', (
    tester,
  ) async {
    final cdp = _Cdp();
    Object? value;
    final result = cdp.reader().call('waitStable', {}).then((reply) {
      value = reply;
    });
    await cdp.evaluated.future;
    await tester.pump(const Duration(seconds: 5));
    expect(value, isNull);
    await tester.pump(const Duration(seconds: 1));
    cdp.promise.complete(_value(true));
    await tester.pump();
    await result;
    expect(value, true);
  });

  test('CDP action returns the value of a later resolved Promise', () async {
    final cdp = _Cdp();
    final reader = cdp.reader();
    final actions = WebView2BrowserActions(
      transport: reader.send,
      call: reader.callMap,
      targetObject: (_) async => null,
      isCurrent: () => cdp.current,
    );
    var settled = false;
    final action = actions.act({'action': 'scroll'}).then((value) {
      settled = true;
      return value;
    });
    await cdp.evaluated.future;
    await Future<void>.delayed(Duration.zero);
    expect(settled, isFalse);
    expect(cdp.calls.last.$2, containsPair('contextId', 42));
    expect(cdp.calls.last.$2, containsPair('returnByValue', true));
    expect(cdp.calls[1].$2, {'frameId': 'main', 'worldName': 'private-agent'});
    final resolved = {
      'ok': true,
      'code': 'OK',
      'beforeRev': 1,
      'afterRev': 7,
      'url': 'https://example.com/',
      'navigated': false,
      'changedRefs': ['e1'],
      'input': 'js',
      'movement': {'moved': true},
    };
    cdp.promise.complete(_value(resolved));
    final result = await action;
    expect(result, resolved);
    final outcome = BrowserActionOutcome.parse(result);
    expect(outcome.code, BrowserActionCode.ok);
    expect(outcome.afterRev, 7);
    expect(outcome.movement, containsPair('moved', true));
    expect(
      cdp.calls.where((item) => item.$1 == 'Runtime.evaluate'),
      hasLength(1),
    );
  });

  test('rejected Promise is a typed error, never a result value', () async {
    final cdp = _Cdp();
    final reader = cdp.reader();
    final actions = WebView2BrowserActions(
      transport: reader.send,
      call: reader.callMap,
      targetObject: (_) async => null,
      isCurrent: () => cdp.current,
    );
    final reply = actions.act({'action': 'scroll'});
    final check = expectLater(
      reply,
      throwsA(
        isA<BrowserSessionException>()
            .having(
              (error) => error.status,
              'status',
              BrowserNavigationStatus.failed,
            )
            .having(
              (error) => error.errorType,
              'type',
              'browser_native_action_unknown',
            ),
      ),
    );
    await cdp.evaluated.future;
    cdp.promise.complete({
      'exceptionDetails': {
        'text': 'Uncaught (in promise)',
        'exception': {'description': 'page content'},
      },
      // Even a value-shaped result must not override exceptionDetails.
      'result': {
        'value': {'code': 'OK'},
      },
    });
    await check;
  });

  test('never resolving Promise returns an unknown timeout outcome', () async {
    final cdp = _Cdp();
    final reader = cdp.reader(deadline: const Duration(milliseconds: 20));
    final actions = WebView2BrowserActions(
      transport: reader.send,
      call: reader.callMap,
      targetObject: (_) async => null,
      isCurrent: () => cdp.current,
    );
    final action = actions.act({'action': 'scroll'});
    final result = await action.timeout(
      const Duration(milliseconds: 200),
      onTimeout: () => {'code': 'TEST_HARNESS_DEADLINE'},
    );
    expect(result['code'], 'TIMEOUT');
    expect(result['ok'], false);
    expect(BrowserActionOutcome.parse(result).code, BrowserActionCode.timeout);
    expect(
      cdp.calls.where((item) => item.$1 == 'Runtime.evaluate'),
      hasLength(1),
    );
  });

  test('plain synchronous and boolean read results still work', () async {
    final cdp = _Cdp()..synchronous = {'code': 'OK'};
    expect(await cdp.reader().call('act', {}), {'code': 'OK'});
    final stable = _Cdp()..synchronous = true;
    expect(await stable.reader().call('waitStable', {}), true);
  });

  test('late result from a changed document cannot become success', () async {
    final cdp = _Cdp();
    final reply = cdp.reader().call('act', {});
    final check = expectLater(reply, throwsA(isA<BrowserSessionException>()));
    await cdp.evaluated.future;
    cdp.current = false;
    cdp.promise.complete(_value({'code': 'OK'}));
    await check;
  });
}
