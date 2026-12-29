// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart'
    show BrowserSessionException;
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';

import '../../../../helpers/service_failure_logs.dart';

class _Controller extends Mock implements InAppWebViewController {}

void main() {
  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.windows,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
  ]) {
    for (final type in ['alert', 'confirm', 'prompt', 'beforeunload']) {
      test(
        '$platform $type retains local content and exact native answer',
        () async {
          final logs = captureServiceFailureLogs();
          final engine = InAppWebViewBrowserSessionEngine.testing(
            platform: platform,
          );
          final session = BrowserSession.create(
            id: 'dialog-session',
            runId: 41,
            currentUrl: Uri.parse(
              'https://example.com:8443/private?secret=query',
            ),
          );
          engine.attachController(session, _Controller());
          addTearDown(engine.dispose);
          await engine.tabs(session, action: 'list');
          final message = 'private-page-content' * 100;
          var completed = false;
          final Future<Object?> held = switch (type) {
            'prompt' => engine.nativePromptRequested(
              session.id,
              message,
              'private-default',
            ),
            'alert' =>
              engine
                  .nativeAlertRequested(session.id, message)
                  .then<Object?>((_) => null),
            'beforeunload' => engine.nativeBeforeUnloadRequested(
              session.id,
              message,
            ),
            _ => engine.nativeConfirmRequested(session.id, message),
          };
          final result = held.then((value) {
            completed = true;
            return value;
          });
          await Future<void>.delayed(Duration.zero);
          expect(completed, false);
          final pending = await engine.pendingDialog(session);
          expect(pending['pending'], true);
          expect(pending['type'], type);
          expect(pending['message'], message);
          expect(pending['origin'], 'https://example.com:8443');
          expect(
            pending['defaultValue'],
            type == 'prompt' ? 'private-default' : null,
          );
          expect(pending['dialog_id'], isA<String>());
          expect(
            await engine.answerTabDialog(
              session,
              tabId: pending['tab_id'] as String,
              pageId: pending['page_id'] as String,
              dialogId: pending['dialog_id'] as String,
              accept: true,
              promptText: type == 'prompt' ? 'private-answer' : null,
            ),
            true,
          );
          expect(
            await result,
            type == 'prompt'
                ? (true, 'private-answer')
                : type == 'alert'
                ? null
                : true,
          );
          expect((await engine.pendingDialog(session))['pending'], false);
          expect(logs.join(), isNot(contains('private-')));
        },
      );
    }
  }

  test(
    'navigation fences a held dialog and cannot answer its replacement',
    () async {
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(
        id: 'session',
        runId: 41,
        currentUrl: Uri.parse('https://example.com'),
      );
      engine.attachController(session, _Controller());
      addTearDown(engine.dispose);
      await engine.tabs(session, action: 'list');
      final first = engine.nativeConfirmRequested(session.id, 'old');
      final old = await engine.pendingDialog(session);
      engine.nativeNavigationStarted(
        session.id,
        url: Uri.parse('https://example.com/next'),
      );
      await engine.answerDialog(session, accept: false);
      expect(await first, false);
      final second = engine.nativeConfirmRequested(session.id, 'new');
      final next = await engine.pendingDialog(session);
      await expectLater(
        engine.answerTabDialog(
          session,
          tabId: old['tab_id'] as String,
          pageId: old['page_id'] as String,
          dialogId: old['dialog_id'] as String,
          accept: true,
        ),
        throwsA(
          isA<BrowserSessionException>().having(
            (error) => error.errorType,
            'errorType',
            'browser_dialog_changed',
          ),
        ),
      );
      expect(
        (await engine.pendingDialog(session))['dialog_id'],
        next['dialog_id'],
      );
      expect(
        await engine.answerTabDialog(
          session,
          tabId: next['tab_id'] as String,
          pageId: next['page_id'] as String,
          dialogId: next['dialog_id'] as String,
          accept: false,
        ),
        true,
      );
      expect(await second, false);
    },
  );

  testWidgets('native dialog deadline logs timeout without page content', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    final session = BrowserSession.create(
      id: 'session',
      runId: 41,
      currentUrl: Uri.parse('https://example.com'),
    );
    engine.attachController(session, _Controller());
    await engine.tabs(session, action: 'list');
    final held = engine.nativePromptRequested(
      session.id,
      'private-message',
      'private-default',
    );
    await tester.pump(const Duration(seconds: 31));
    expect(await held, (false, null));
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.browser_dialog_answer.timed_out'),
          contains('errorCode='),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('private-')));
    await engine.dispose();
  });
}
