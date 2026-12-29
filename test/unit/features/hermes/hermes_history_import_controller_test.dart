// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/history_import_provider.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_controller.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';

import '../../../helpers/history_import_fake.dart';

void main() {
  late FakeHistory fake;
  late ProviderContainer container;
  final provider = hermesHistoryImportControllerProvider('gw');
  ProviderSubscription<HermesHistoryImportViewState>? subscription;
  HermesHistoryImportController control() {
    subscription ??= container.listen(provider, (_, _) {});
    return container.read(provider.notifier);
  }

  late List<String> logs;
  HermesHistoryImportViewState current() => container.read(provider);
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    fake = FakeHistory();
    container = ProviderContainer(
      overrides: [hermesHistoryImportPortProvider.overrideWithValue(fake)],
    );
    subscription = null;
  });
  tearDown(() {
    container.dispose();
    AppLogger.instance.clearSessionSink();
    final output = logs.join('\n');
    for (final canary in [
      'private-session',
      'private-title',
      'private-text',
      'private-platform',
    ]) {
      expect(output, isNot(contains(canary)));
    }
  });
  void event(String operation, [String outcome = 'ok']) {
    expect(
      logs.where(
        (l) =>
            l.contains('event=api.history_import.$outcome') &&
            l.contains('operation=$operation '),
      ),
      isNotEmpty,
    );
  }

  test(
    'local checkpoints precede listing; complete chats cannot be selected',
    () async {
      fake.saved = [
        {
          'conversationId': 1,
          'session': 'private-session-a',
          'state': 'complete',
        },
      ];
      await control().open();
      expect(fake.calls, ['local', 'list:']);
      expect(
        current().conversations.first.status,
        HermesPastConversationStatus.imported,
      );
      control().toggle('private-session-a');
      expect(current().selected, isEmpty);
      control().selectAll();
      expect(current().selected, {'private-session-b'});
      control().clearSelection();
      expect(current().selected, isEmpty);
      control().toggle('private-session-b');
      control().toggle('private-session-b');
      expect(current().selected, isEmpty);
    },
  );
  test('open follows the opaque next cursor before selection', () async {
    fake.next = 'opaque-next';
    await control().open();
    control().selectAll();
    await control().showMore();
    expect(fake.calls, ['local', 'list:', 'list:opaque-next']);
    expect(current().conversations, hasLength(3));
    expect(current().selected, hasLength(3));
    expect(current().hasMore, isFalse);
  });
  for (final code in ['history_source_changed', 'history_message_limit']) {
    test(
      'per-session connector refusal preserves $code in exported logs',
      () async {
        fake.failBegin = 'private-session-a';
        fake.beginError = HermesE2eRemoteRefusal(
          code,
          operation: 'history_import_v1',
          requestId: 'private-request',
        );
        await control().open();
        control().selectAll();
        await control().importSelected();
        event('session_failed', 'failed');
        expect(logs.join(), contains('connectorCode=$code'));
        expect(logs.join(), contains('errorCode=hermes_connector_refused'));
        expect(logs.join(), isNot(contains('private-request')));
      },
    );
  }
  Map<String, dynamic> row(String id, int time) => {
    'session': id,
    'title': 'private-title',
    'importedFrom': 'private-platform',
    'startedAt': time,
    'messageCount': 2,
  };
  test('full catalog is sorted newest first with session ties', () async {
    fake.catalog = [
      [row('old', 1), row('b', 5)],
      [row('new', 10), row('a', 5)],
    ];
    await control().open();
    expect(current().conversations.map((r) => r.session), [
      'new',
      'a',
      'b',
      'old',
    ]);
    expect(current().loadingMore, isFalse);
    event('list_complete');
    expect(logs.join(), contains('pages=2'));
    expect(logs.join(), contains('sessions=4'));
  });
  test(
    '500-session cap keeps explicit Show more and counts its pages',
    () async {
      fake.catalog = [
        for (var p = 0; p < 26; p++)
          [for (var r = 0; r < 20; r++) row('p$p-r$r', p * 20 + r)],
      ];
      await control().open();
      expect(current().conversations, hasLength(500));
      expect(current().hasMore, isTrue);
      expect(current().loadingMore, isFalse);
      expect(logs.join(), contains('capReached=true'));
      await control().showMore();
      expect(current().conversations, hasLength(520));
      expect(current().hasMore, isFalse);
      expect(logs.join(), contains('pages=26'));
    },
  );
  test('received rows remain usable while later metadata pages load', () async {
    fake.next = 'next';
    fake.listGate = Completer<void>();
    final loading = control().open();
    await fake.listStarted.future;
    expect(current().phase, HermesHistoryListPhase.ready);
    expect(current().conversations, hasLength(2));
    expect(current().loadingMore, isTrue);
    control().toggle('private-session-a');
    fake.listGate!.complete();
    await loading;
    expect(current().selected, {'private-session-a'});
    expect(current().loadingMore, isFalse);
  });
  test(
    'retry imports only the preselected failed sessions and logs its flag',
    () async {
      fake.failSession = 'private-session-a';
      await control().open();
      control().selectAll();
      await control().importSelected();
      expect(current().selected, {'private-session-a'});
      fake.failSession = null;
      await control().importSelected();
      expect(current().run!.total, 1);
      expect(current().run!.done, 1);
      expect(current().selected, isEmpty);
      expect(logs.join(), contains('retryFailed=true'));
      expect(current().allImported, isTrue);
      event('all_imported');
    },
  );
  test(
    'timeout while listing has its own outcome for the pairing offer',
    () async {
      fake.listTimeout = true;
      await control().open();
      expect(current().phase, HermesHistoryListPhase.failed);
      expect(current().listTimedOut, isTrue);
      event('list', 'timed_out');
    },
  );
  test(
    'begins every job before sequential pages; all steps are content free',
    () async {
      await control().open();
      control().selectAll();
      await control().importSelected();
      expect(fake.calls, [
        'local',
        'list:',
        'begin:private-session-a',
        'begin:private-session-b',
        'page:1',
        'page:1',
        'page:2',
        'page:2',
      ]);
      expect(fake.jobs.map((j) => j['job']).toSet(), hasLength(2));
      for (final job in fake.jobs) {
        expect(job['job'], matches(RegExp(r'^[0-9a-f]{32}$')));
        expect(job['runTotal'], 2);
        expect(job['run'], fake.jobs.first['run']);
      }
      expect(current().run!.finished, isTrue);
      expect(current().run!.done, 2);
      expect(current().selected, isEmpty);
      expect(
        current().conversations.every(
          (c) => c.status == HermesPastConversationStatus.imported,
        ),
        isTrue,
      );
      event('run_started', 'started');
      event('page_committed');
      event('session_complete');
      event('run_finished');
    },
  );
  for (final stage in ['begin', 'page']) {
    test(
      'a $stage failure counts once and does not stop other sessions',
      () async {
        if (stage == 'begin') {
          fake.failBegin = 'private-session-a';
        } else {
          fake.failSession = 'private-session-a';
        }
        await control().open();
        control().selectAll();
        await control().importSelected();
        expect(current().run!.done, 1);
        expect(current().run!.failed, 1);
        expect(current().run!.finished, isTrue);
        expect(
          current().conversations.first.status,
          HermesPastConversationStatus.failed,
        );
        expect(current().selected, {'private-session-a'});
        event('session_failed', 'failed');
        event('run_finished');
      },
    );
  }
  test(
    'cancel waits for commit, pauses, then explicit resume continues',
    () async {
      fake.pageGate = Completer<void>();
      await control().open();
      control().selectAll();
      final work = control().importSelected();
      await fake.pageStarted.future;
      expect(
        current().conversations.first.status,
        HermesPastConversationStatus.importing,
      );
      final cancel = control().cancel();
      expect(current().run!.cancelling, isTrue);
      fake.pageGate!.complete();
      await work;
      await cancel;
      expect(current().run!.paused, isTrue);
      expect(fake.calls.last, 'cancel');
      expect(fake.jobs.first['state'], 'cancelled');
      final count = fake.pages;
      await Future<void>.delayed(Duration.zero);
      expect(fake.pages, count);
      await control().resume();
      expect(current().run!.done, 2);
      expect(current().run!.finished, isTrue);
      expect(fake.calls.where((c) => c == 'resume'), hasLength(2));
      event('run_cancelled', 'cancelled');
      event('run_paused', 'degraded');
      event('run_resumed', 'started');
    },
  );
  test(
    'saved run is paused locally, with no auto-list or auto-resume',
    () async {
      fake.saved = [
        {
          'conversationId': 1,
          'session': 'private-session-a',
          'job': 'a' * 32,
          'run': 'run',
          'runTotal': 2,
          'state': 'complete',
        },
        {
          'conversationId': 2,
          'session': 'private-session-b',
          'job': 'b' * 32,
          'run': 'run',
          'runTotal': 2,
          'state': 'cancelled',
        },
      ];
      fake.jobs.addAll(fake.saved);
      control();
      await Future<void>.delayed(Duration.zero);
      expect(fake.calls, ['local']);
      expect(current().run!.paused, isTrue);
      expect(current().run!.done, 1);
      expect(current().run!.total, 2);
      await control().open();
      expect(fake.calls, ['local', 'list:']);
      expect(current().run!.paused, isTrue);
      await control().resume();
      expect(current().run!.done, 2);
      expect(fake.calls.where((c) => c == 'resume'), hasLength(1));
    },
  );
  test('list failure shows failed, logs, then Retry reloads', () async {
    fake.listFails = true;
    await control().open();
    expect(current().phase, HermesHistoryListPhase.failed);
    event('list', 'failed');
    fake.listFails = false;
    await control().reload();
    expect(current().phase, HermesHistoryListPhase.ready);
  });
  test('pagination failure logs and Retry reloads the first page', () async {
    fake.next = 'more';
    fake.failListPage = 1;
    await control().open();
    expect(current().phase, HermesHistoryListPhase.failed);
    event('list_more', 'failed');
    fake.failListPage = null;
    fake.next = null;
    await control().reload();
    expect(fake.calls.last, 'list:');
  });
  test('local recovery failure is visible, logged and retryable', () async {
    fake.localFails = true;
    await control().open();
    expect(current().phase, HermesHistoryListPhase.failed);
    event('restore', 'failed');
    expect(fake.calls, ['local']);
    fake.localFails = false;
    await control().reload();
    expect(current().phase, HermesHistoryListPhase.ready);
  });
  test('timeout is unknown: pause without counting a failed session', () async {
    fake.timeoutPage = true;
    await control().open();
    control().selectAll();
    await control().importSelected();
    expect(current().run!.paused, isTrue);
    expect(current().run!.failed, 0);
    event('session_page', 'timed_out');
    fake.timeoutPage = false;
    await control().resume();
    expect(current().run!.done, 2);
  });
  test('active import survives closing the screen listener', () async {
    fake.pageGate = Completer<void>();
    await control().open();
    control().selectAll();
    final work = control().importSelected();
    await fake.pageStarted.future;
    subscription!.close();
    subscription = null;
    await Future<void>.delayed(Duration.zero);
    fake.pageGate!.complete();
    await work;
    event('run_finished');
    expect(fake.pages, 4);
  });
  test(
    'unknown begin pauses and retries the same job on explicit resume',
    () async {
      fake.timeoutBegin = 'private-session-a';
      await control().open();
      control().selectAll();
      await control().importSelected();
      expect(current().run!.paused, isTrue);
      expect(current().run!.failed, 0);
      expect(fake.pages, 0);
      event('session_begin', 'timed_out');
      fake.timeoutBegin = null;
      await control().resume();
      expect(fake.beginIds.first, fake.beginIds.last);
      expect(current().run!.done, 2);
      expect(current().run!.finished, isTrue);
    },
  );
  test('cancel error stays paused and its failure is logged', () async {
    fake.pageGate = Completer<void>();
    fake.failControl = 'cancel';
    await control().open();
    control().selectAll();
    final work = control().importSelected();
    await fake.pageStarted.future;
    final cancel = control().cancel();
    fake.pageGate!.complete();
    await work;
    await cancel;
    expect(current().run!.paused, isTrue);
    event('cancel', 'failed');
    fake.failControl = null;
    await control().resume();
    expect(current().run!.done, 2);
  });
  test('resume errors count failed sessions and log each failure', () async {
    fake.pageGate = Completer<void>();
    await control().open();
    control().selectAll();
    final work = control().importSelected();
    await fake.pageStarted.future;
    final cancel = control().cancel();
    fake.pageGate!.complete();
    await work;
    await cancel;
    fake.failControl = 'resume';
    await control().resume();
    expect(current().run!.failed, 2);
    expect(current().run!.finished, isTrue);
    event('session_failed', 'failed');
  });
  test(
    'replacing the partition fences an old page result and old selection',
    () async {
      fake.pageGate = Completer<void>();
      await control().open();
      control().selectAll();
      final work = control().importSelected();
      await fake.pageStarted.future;
      final next = FakeHistory();
      container.updateOverrides([
        hermesHistoryImportPortProvider.overrideWithValue(next),
      ]);
      await container.pump();
      fake.pageGate!.complete();
      await work;
      expect(current().run, isNull);
      expect(current().selected, isEmpty);
      expect(next.calls, ['local']);
    },
  );
  test(
    'missing begin checkpoints count as failed without trapping the run',
    () async {
      fake.saved = [
        {
          'conversationId': 1,
          'session': 'private-session-a',
          'job': 'a' * 32,
          'run': 'run',
          'runTotal': 3,
          'state': 'complete',
        },
        {
          'conversationId': 2,
          'session': 'private-session-b',
          'job': 'b' * 32,
          'run': 'run',
          'runTotal': 3,
          'state': 'cancelled',
        },
      ];
      fake.jobs.addAll(fake.saved);
      await control().open();
      expect(current().run!.paused, isTrue);
      await control().resume();
      expect(current().run!.done, 2);
      expect(current().run!.failed, 1);
      expect(current().run!.total, 3);
      expect(current().run!.finished, isTrue);
      event('session_failed', 'failed');
    },
  );
  test('checkpoint read failure on resume stays paused and logs', () async {
    fake.timeoutPage = true;
    await control().open();
    control().selectAll();
    await control().importSelected();
    fake.localFails = true;
    await control().resume();
    expect(current().run!.paused, isTrue);
    event('restore', 'failed');
  });
  test('cancel during begin stops before opening the remaining jobs', () async {
    fake.beginGate = Completer<void>();
    await control().open();
    control().selectAll();
    final work = control().importSelected();
    await fake.beginStarted.future;
    final cancel = control().cancel();
    fake.beginGate!.complete();
    await work;
    await cancel;
    expect(current().run!.paused, isTrue);
    expect(fake.pages, 0);
    expect(fake.beginIds, hasLength(1));
    expect(fake.calls.last, 'cancel');
    await control().resume();
    expect(current().run!.done, 2);
  });
  test('a final page that wins the cancel race stays imported', () async {
    fake.completeFirstPage = true;
    fake.pageGate = Completer<void>();
    await control().open();
    control().selectAll();
    final work = control().importSelected();
    await fake.pageStarted.future;
    final cancel = control().cancel();
    fake.pageGate!.complete();
    await work;
    await cancel;
    expect(current().run!.paused, isTrue);
    expect(current().run!.done, 1);
    expect(
      current().conversations.first.status,
      HermesPastConversationStatus.imported,
    );
    event('session_complete');
  });
  test(
    'catalog paging finds the active job beyond the first list page',
    () async {
      fake.next = 'more';
      fake.pageGate = Completer<void>();
      fake.saved = [
        {
          'conversationId': 1,
          'session': 'private-session-a',
          'job': 'a' * 32,
          'run': 'run',
          'runTotal': 2,
          'state': 'complete',
        },
        {
          'conversationId': 2,
          'session': 'private-session-c',
          'job': 'c' * 32,
          'run': 'run',
          'runTotal': 2,
          'state': 'cancelled',
        },
      ];
      fake.jobs.addAll(fake.saved);
      await control().open();
      final work = control().resume();
      await fake.pageStarted.future;
      await control().showMore();
      expect(
        current().conversations.last.status,
        HermesPastConversationStatus.importing,
      );
      expect(
        current().conversations[1].status,
        HermesPastConversationStatus.available,
      );
      fake.pageGate!.complete();
      await work;
    },
  );
}
