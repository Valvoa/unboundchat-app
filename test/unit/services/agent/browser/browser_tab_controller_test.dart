// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_tab.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart'
    show BrowserDownloadCandidate;
import 'package:unboundchat/services/agent/browser/browser_tab_controller.dart';
import '../../../../helpers/service_failure_logs.dart';

void main() {
  BrowserTabController<Object> controller() => BrowserTabController<Object>(
    runId: 7,
    sessionId: 'session',
    closePage: (_) async {},
    closeWithin: const Duration(milliseconds: 10),
  );

  test(
    'R1 answer that navigates clears dialog and reports navigation',
    () async {
      final tabs = controller();
      final tab = tabs.admit(Object());
      tabs.observePage(tab.id, 'doc-1');
      final dialog = tabs.holdDialog(
        tab.id,
        pageId: 'doc-1',
        type: 'confirm',
        answer: (_, _) async => tabs.observePage(tab.id, 'doc-2'),
      );
      final result = await tabs.answerDialog(tab.id, dialog, accept: true);
      expect(result.pageNavigated, isTrue);
      expect(tabs.pendingDialog(tab.id), isNull);
      tabs.holdDialog(
        tab.id,
        pageId: 'doc-2',
        type: 'confirm',
        answer: (_, _) async {},
      );
    },
  );

  test(
    'R1 timeout stays unknown and a late answer cannot clear replacement',
    () async {
      final tabs = controller();
      final tab = tabs.admit(Object());
      tabs.observePage(tab.id, 'doc');
      final native = Completer<void>();
      final old = tabs.holdDialog(
        tab.id,
        pageId: 'doc',
        type: 'alert',
        answer: (_, _) => native.future,
      );
      await expectLater(
        tabs.answerDialog(tab.id, old, accept: true),
        throwsA(isA<TimeoutException>()),
      );
      expect(tabs.pendingDialog(tab.id)!.unknown, isTrue);
      final next = tabs.holdDialog(
        tab.id,
        pageId: 'doc',
        type: 'confirm',
        answer: (_, _) async {},
      );
      native.complete();
      await Future<void>.delayed(Duration.zero);
      expect(tabs.pendingDialog(tab.id), same(next));
      await tabs.answerDialog(tab.id, next, accept: false);
      expect(tabs.pendingDialog(tab.id), isNull);
    },
  );

  test(
    'R1 rejected native answer cannot be replayed and new dialog replaces it',
    () async {
      final tabs = controller();
      final tab = tabs.admit(Object());
      tabs.observePage(tab.id, 'doc');
      var attempts = 0;
      final old = tabs.holdDialog(
        tab.id,
        pageId: 'doc',
        type: 'confirm',
        answer: (_, _) async {
          attempts++;
          throw StateError('native rejected');
        },
      );
      await expectLater(
        tabs.answerDialog(tab.id, old, accept: false),
        throwsA(isA<StateError>()),
      );
      expect(tabs.pendingDialog(tab.id)!.unknown, isTrue);
      await expectLater(
        tabs.answerDialog(tab.id, old, accept: true),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.staleDialog,
          ),
        ),
      );
      final next = tabs.holdDialog(
        tab.id,
        pageId: 'doc',
        type: 'confirm',
        answer: (_, _) async {},
      );
      await tabs.answerDialog(tab.id, next, accept: false);
      expect(attempts, 1);
    },
  );

  test(
    'T1 external close clears only its dialog without a native answer',
    () async {
      final tabs = controller();
      final tab = tabs.admit(Object());
      tabs.observePage(tab.id, 'doc');
      final oldAnswers = <bool>[];
      final nextAnswers = <bool>[];
      final old = tabs.holdDialog(
        tab.id,
        pageId: 'doc',
        type: 'confirm',
        answer: (accept, _) async => oldAnswers.add(accept),
      );
      expect(tabs.dialogClosedExternally(tab.id, old), isTrue);
      expect(tabs.pendingDialog(tab.id), isNull);
      final next = tabs.holdDialog(
        tab.id,
        pageId: 'doc',
        type: 'confirm',
        answer: (accept, _) async => nextAnswers.add(accept),
      );
      expect(tabs.dialogClosedExternally(tab.id, old), isFalse);
      expect(tabs.pendingDialog(tab.id), same(next));
      expect(tabs.dialogClosedExternally(tab.id, next), isTrue);
      expect(tabs.dialogClosedExternally(tab.id, next), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(tabs.pendingDialog(tab.id), isNull);
      expect(oldAnswers, isEmpty);
      expect(nextAnswers, isEmpty);
    },
  );

  test('re-binding a current ref keeps it through bounded eviction', () {
    final tabs = controller();
    final tab = tabs.admit(Object());
    tabs.observePage(tab.id, 'doc');
    final current = tabs.bindReference(tab.id, frameId: 'main', ref: 'current');
    for (var i = 0; i < 2999; i++) {
      tabs.bindReference(tab.id, frameId: 'main', ref: '$i');
    }
    expect(
      tabs.bindReference(tab.id, frameId: 'main', ref: 'current'),
      same(current),
    );
    tabs.bindReference(tab.id, frameId: 'main', ref: 'next');
    tabs.requireReference(tab.id, current);
  });

  test('SF1 refs and permits evict oldest and fail closed', () {
    final tabs = controller();
    final tab = tabs.admit(Object());
    tabs.observePage(tab.id, 'doc');
    final first = tabs.bindReference(tab.id, frameId: 'main', ref: '0');
    for (var i = 1; i <= 3000; i++) {
      tabs.bindReference(tab.id, frameId: 'main', ref: '$i');
    }
    expect(
      () => tabs.requireReference(tab.id, first),
      throwsA(
        isA<BrowserTabException>().having(
          (e) => e.fault,
          'fault',
          BrowserTabFault.staleReference,
        ),
      ),
    );
    final fresh = tabs.bindReference(tab.id, frameId: 'main', ref: '3000');
    final oldest = tabs.mintPermit(fresh, operation: 'submit', digest: '0');
    BrowserTabPermit? latest;
    for (var i = 1; i <= 32; i++) {
      latest = tabs.mintPermit(fresh, operation: 'submit', digest: '$i');
    }
    expect(
      () =>
          tabs.consumePermit(tab.id, oldest, operation: 'submit', digest: '0'),
      throwsA(
        isA<BrowserTabException>().having(
          (e) => e.fault,
          'fault',
          BrowserTabFault.permitMismatch,
        ),
      ),
    );
    tabs.consumePermit(tab.id, latest!, operation: 'submit', digest: '32');
  });

  test('R1 Stop still refuses late native dialog success', () async {
    final tabs = BrowserTabController<Object>(
      runId: 7,
      sessionId: 'session',
      closePage: (_) async {},
    );
    final tab = tabs.admit(Object());
    tabs.observePage(tab.id, 'doc');
    final native = Completer<void>();
    final dialog = tabs.holdDialog(
      tab.id,
      pageId: 'doc',
      type: 'confirm',
      answer: (_, _) => native.future,
    );
    final answering = tabs.answerDialog(tab.id, dialog, accept: false);
    final refused = expectLater(
      answering,
      throwsA(
        isA<BrowserTabException>().having(
          (e) => e.fault,
          'fault',
          BrowserTabFault.unknownTab,
        ),
      ),
    );
    await tabs.closeAll();
    native.complete();
    await refused;
  });

  test('SF3 dialog message is bounded and private', () {
    final tabs = controller();
    final tab = tabs.admit(Object());
    tabs.observePage(tab.id, 'doc');
    final dialog = tabs.holdDialog(
      tab.id,
      pageId: 'doc',
      type: 'confirm',
      message: 'x' * 501,
      answer: (bool _, String? _) async {},
    );
    expect(dialog.message, 'x' * 500);
  });

  test('SF4 dialog timeout has a dedicated warning event', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final tabs = controller();
    final tab = tabs.admit(Object());
    tabs.observePage(tab.id, 'doc');
    final native = Completer<void>();
    final dialog = tabs.holdDialog(
      tab.id,
      pageId: 'doc',
      type: 'confirm',
      answer: (_, _) => native.future,
    );
    await expectLater(
      tabs.answerDialog(tab.id, dialog, accept: false),
      throwsA(isA<TimeoutException>()),
    );
    expect(
      lines.single,
      contains('event=agent.browser_dialog_answer.timed_out'),
    );
    expect(lines.single, contains('WARNING'));
    native.complete();
  });

  test(
    'valid permit is single-use and exact page/frame/payload are required',
    () {
      final tabs = BrowserTabController<Object>(
        runId: 7,
        sessionId: 'session',
        closePage: (_) async {},
      );
      final parent = tabs.admit(Object());
      tabs.observePage(parent.id, 'doc');
      final ref = tabs.bindReference(parent.id, frameId: 'main', ref: 'e1');
      expect(
        () => tabs.requireReference(parent.id, ref, frameId: 'foreign'),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.wrongOwner,
          ),
        ),
      );
      expect(
        () => tabs.requireReference(parent.id, ref, pageId: 'foreign'),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.staleReference,
          ),
        ),
      );
      final permit = tabs.mintPermit(
        ref,
        operation: 'submit',
        digest: 'body-a',
      );
      expect(
        () => tabs.consumePermit(
          parent.id,
          permit,
          operation: 'submit',
          digest: 'body-b',
        ),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.permitMismatch,
          ),
        ),
      );
      tabs.consumePermit(
        parent.id,
        permit,
        operation: 'submit',
        digest: 'body-a',
      );
      expect(
        () => tabs.consumePermit(
          parent.id,
          permit,
          operation: 'submit',
          digest: 'body-a',
        ),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.permitMismatch,
          ),
        ),
      );
      tabs.observePage(parent.id, 'new-doc');
      expect(
        () => tabs.requireReference(parent.id, ref),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.staleReference,
          ),
        ),
      );
    },
  );

  test(
    'dialog answer cannot target a new document or replay an unknown answer',
    () async {
      final tabs = BrowserTabController<Object>(
        runId: 7,
        sessionId: 'session',
        closePage: (_) async {},
        closeWithin: const Duration(milliseconds: 10),
      );
      final parent = tabs.admit(Object());
      tabs.observePage(parent.id, 'doc');
      var answers = 0;
      final callback = Completer<void>();
      final dialog = tabs.holdDialog(
        parent.id,
        pageId: 'doc',
        type: 'confirm',
        answer: (accept, text) {
          answers++;
          return callback.future;
        },
      );
      await expectLater(
        tabs.answerDialog(parent.id, dialog, accept: true),
        throwsA(isA<TimeoutException>()),
      );
      await expectLater(
        tabs.answerDialog(parent.id, dialog, accept: true),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.staleDialog,
          ),
        ),
      );
      callback.complete();
      expect(answers, 1);
      tabs.observePage(parent.id, 'new-doc');
      await expectLater(
        tabs.answerDialog(parent.id, dialog, accept: true),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.staleDialog,
          ),
        ),
      );
      expect(answers, 1);
    },
  );

  test('console content and unacknowledged download staging are bounded', () {
    final tabs = BrowserTabController<Object>(
      runId: 7,
      sessionId: 'session',
      closePage: (_) async {},
    );
    final parent = tabs.admit(Object());
    for (var index = 0; index < 101; index++) {
      tabs.addConsole(parent.id, '$index');
    }
    expect(tabs.console(parent.id), hasLength(100));
    expect(tabs.console(parent.id).first, '1');
    tabs.addConsole(parent.id, 'a' * 1001);
    expect(tabs.console(parent.id).last.length, 1000);
    const candidate = BrowserDownloadCandidate(
      path: '/owned',
      name: 'file',
      bytes: 5,
    );
    for (var index = 0; index < 32; index++) {
      tabs.addDownload(parent.id, candidate);
    }
    final tickets = tabs.takeDownloads(parent.id);
    expect(tickets, hasLength(32));
    expect(
      () => tabs.addDownload(parent.id, candidate),
      throwsA(
        isA<BrowserTabException>().having(
          (e) => e.fault,
          'fault',
          BrowserTabFault.bufferLimit,
        ),
      ),
    );
    tabs.acknowledgeDownload(parent.id, tickets.first);
    tabs.addDownload(parent.id, candidate);
  });

  test('tab tool facts keep URL query and credentials out', () {
    final tabs = BrowserTabController<Object>(
      runId: 7,
      sessionId: 'session',
      closePage: (_) async {},
    );
    final parent = tabs.admit(Object());
    tabs.observePage(
      parent.id,
      'doc',
      url: Uri.parse('https://example.com/path?q=private#fragment'),
    );
    expect(tabs.list().single.toToolJson()['url'], 'https://example.com/path');
    tabs.observePage(
      parent.id,
      'doc',
      url: Uri.parse('https://user:password@example.com/path'),
    );
    expect(tabs.list().single.toToolJson().containsKey('url'), isFalse);
  });

  test('observing the same target twice keeps one stable reference', () {
    final tabs = BrowserTabController<Object>(
      runId: 7,
      sessionId: 'session',
      closePage: (_) async {},
    );
    final parent = tabs.admit(Object());
    tabs.observePage(parent.id, 'doc');
    final first = tabs.bindReference(parent.id, frameId: 'main', ref: 'e1');
    final again = tabs.bindReference(parent.id, frameId: 'main', ref: 'e1');
    expect(again, same(first));
  });

  test(
    'Stop retains only failed native closes, then retries those handles',
    () async {
      final failureLogs = captureServiceFailureLogs();

      final closed = <String>[];
      var fail = true;
      final tabs = BrowserTabController<String>(
        runId: 7,
        sessionId: 'session',
        closePage: (page) async {
          closed.add(page);
          if (page == 'child' && fail) throw StateError('native close refused');
        },
      );
      final parent = tabs.admit('parent');
      final child = tabs.admit('child', openerId: parent.id);
      await expectLater(
        tabs.closeAll(),
        throwsA(
          isA<BrowserTabCleanupException>().having(
            (error) => error.failures.keys.toList(),
            'debt',
            [child.id],
          ),
        ),
      );
      expect(closed, containsAll(['parent', 'child']));
      expect(tabs.cleanupDebt, {child.id: 'child'});
      expect(tabs.activePage, isNull);
      expect(
        () => tabs.admit('late'),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.retired,
          ),
        ),
      );
      fail = false;
      await tabs.closeAll();
      expect(tabs.cleanupDebt, isEmpty);
      expect(closed.where((page) => page == 'parent'), hasLength(1));

      await Future<void>.delayed(Duration.zero);
      expectServiceFailureLog(
        failureLogs,
        event: 'agent.browser_observation.degraded',
        source: 'browser_tab_controller',
      );
    },
  );

  test(
    'close child keeps parent; late close settles exact timeout debt',
    () async {
      final pending = Completer<void>();
      var closes = 0;
      final tabs = BrowserTabController<String>(
        runId: 7,
        sessionId: 'session',
        closeWithin: const Duration(milliseconds: 10),
        closePage: (page) async {
          closes++;
          if (page == 'child') await pending.future;
        },
      );
      final parent = tabs.admit('parent');
      final child = tabs.admit('child', openerId: parent.id);
      await expectLater(tabs.close(child.id), throwsA(isA<TimeoutException>()));
      expect(tabs.activePage, 'parent');
      expect(tabs.cleanupDebt, {child.id: 'child'});
      await expectLater(tabs.close(child.id), throwsA(isA<TimeoutException>()));
      expect(closes, 1);
      pending.complete();
      await Future<void>.delayed(Duration.zero);
      expect(tabs.cleanupDebt, isEmpty);
      expect(tabs.list().single.id, parent.id);
      await tabs.closeAll();
    },
  );

  test(
    'background confirm waits for its exact tab/page/dialog answer',
    () async {
      final tabs = BrowserTabController<Object>(
        runId: 7,
        sessionId: 'session',
        closePage: (_) async {},
      );
      final parent = tabs.admit(Object());
      tabs.observePage(parent.id, 'parent-page');
      final answers = <bool>[];
      final dialog = tabs.holdDialog(
        parent.id,
        pageId: 'parent-page',
        type: 'confirm',
        answer: (accept, text) async {
          answers.add(accept);
        },
      );
      final child = tabs.admit(Object(), openerId: parent.id);
      tabs.observePage(child.id, 'child-page');
      await Future<void>.delayed(Duration.zero);
      expect(answers, isEmpty);
      expect(tabs.pendingDialog(parent.id), same(dialog));
      await expectLater(
        tabs.answerDialog(child.id, dialog, accept: true),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.wrongOwner,
          ),
        ),
      );
      expect(answers, isEmpty);
      await tabs.answerDialog(parent.id, dialog, accept: false);
      expect(answers, [false]);
      await expectLater(
        tabs.answerDialog(parent.id, dialog, accept: true),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.staleDialog,
          ),
        ),
      );
      expect(answers, [false]);
    },
  );

  test('console and downloads remain in the source tab', () {
    final tabs = BrowserTabController<Object>(
      runId: 7,
      sessionId: 'session',
      closePage: (_) async {},
    );
    final parent = tabs.admit(Object());
    tabs.addConsole(parent.id, 'parent console');
    tabs.addDownload(
      parent.id,
      const BrowserDownloadCandidate(
        path: '/owned/download',
        name: 'file',
        bytes: 5,
      ),
    );
    final child = tabs.admit(Object(), openerId: parent.id);
    expect(tabs.console(child.id), isEmpty);
    expect(tabs.takeDownloads(child.id), isEmpty);
    expect(tabs.console(parent.id), ['parent console']);
    final download = tabs.takeDownloads(parent.id).single;
    expect(download.candidate.bytes, 5);
    expect(
      () => tabs.acknowledgeDownload(child.id, download),
      throwsA(
        isA<BrowserTabException>().having(
          (e) => e.fault,
          'fault',
          BrowserTabFault.wrongOwner,
        ),
      ),
    );
    tabs.requireDownload(parent.id, download);
    tabs.acknowledgeDownload(parent.id, download);
    expect(
      () => tabs.requireDownload(parent.id, download),
      throwsA(
        isA<BrowserTabException>().having(
          (e) => e.fault,
          'fault',
          BrowserTabFault.wrongOwner,
        ),
      ),
    );
    expect(tabs.takeDownloads(parent.id), isEmpty);
  });

  test(
    'parent refs and approvals cannot act in a child or survive a switch',
    () {
      final tabs = BrowserTabController<Object>(
        runId: 7,
        sessionId: 'session',
        closePage: (_) async {},
      );
      final parent = tabs.admit(Object());
      tabs.observePage(parent.id, 'parent-page');
      final ref = tabs.bindReference(parent.id, frameId: 'main', ref: 'e1');
      final permit = tabs.mintPermit(
        ref,
        operation: 'submit',
        digest: 'digest',
      );
      final child = tabs.admit(Object(), openerId: parent.id);
      tabs.observePage(child.id, 'child-page');
      expect(
        () => tabs.requireReference(child.id, ref),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.wrongOwner,
          ),
        ),
      );
      expect(
        () => tabs.consumePermit(
          child.id,
          permit,
          operation: 'submit',
          digest: 'digest',
        ),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.wrongOwner,
          ),
        ),
      );
      tabs.switchTo(parent.id);
      expect(
        () => tabs.requireReference(parent.id, ref),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.staleReference,
          ),
        ),
      );
      expect(
        () => tabs.consumePermit(
          parent.id,
          permit,
          operation: 'submit',
          digest: 'digest',
        ),
        throwsA(
          isA<BrowserTabException>().having(
            (e) => e.fault,
            'fault',
            BrowserTabFault.staleReference,
          ),
        ),
      );
    },
  );

  test('tabs have stable run-owned IDs, opener and a typed cap', () {
    final tabs = BrowserTabController<Object>(
      runId: 7,
      sessionId: 'session',
      maxTabs: 2,
      closePage: (_) async {},
    );
    final parent = tabs.admit(Object());
    final child = tabs.admit(Object(), openerId: parent.id);
    expect(child.id, isNot(parent.id));
    expect(child.openerId, parent.id);
    expect(child.createdOrder, 1);
    expect(tabs.list().map((tab) => tab.id), [parent.id, child.id]);
    expect(tabs.list().map((tab) => tab.active), [false, true]);
    expect(tabs.list().every((tab) => tab.runId == 7), isTrue);
    expect(
      () => tabs.admit(Object()),
      throwsA(
        isA<BrowserTabException>().having(
          (error) => error.fault,
          'fault',
          BrowserTabFault.limit,
        ),
      ),
    );
  });
}
