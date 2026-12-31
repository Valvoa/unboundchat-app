// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_models.dart';
import 'package:unboundchat/services/agent/agent_run_notification_ids.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/controlled_deadline_clock.dart';

/// N19 (phone check 1.5.157): a "Needs your input" posted while the app was
/// in the background stayed in the shade after the approval was answered in
/// the app. Every way a request ends must withdraw it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final attention1 = agentRunAttentionNotificationId('sync-1');

  group('a shown request is withdrawn when', () {
    test('answered in the app on the retained engine', () async {
      final h = _Harness();
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);

      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      expect(h.events, ['post:Needs your input:chat:7:70']);

      // The same isolate sees the in-app answer while in the foreground.
      h.foreground = true;
      await h.emit([_run(AgentRunStatus.running)]);
      expect(h.events.last, 'cancel:$attention1');

      await h.emit([_run(AgentRunStatus.completed)]);
      expect(
        h.events,
        ['post:Needs your input:chat:7:70', 'cancel:$attention1'],
        reason: 'finishing in the foreground posts and cancels nothing more',
      );
    });

    test('answered after tapping the notification', () async {
      final taps = StreamController<String?>(sync: true);
      addTearDown(taps.close);
      final h = _Harness(taps: taps.stream);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);

      taps.add('chat:7:70');
      h.foreground = true;
      await h.emit([_run(AgentRunStatus.running)]);

      expect(h.events, [
        'post:Needs your input:chat:7:70',
        'cancel:$attention1',
      ]);
    });

    test('cancelled from the ongoing notification', () async {
      final h = _Harness();
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);

      await h.emit([_run(AgentRunStatus.cancelled, waiting: true)]);

      expect(h.events, [
        'post:Needs your input:chat:7:70',
        'cancel:$attention1',
      ]);
    });

    for (final (status, body) in [
      (AgentRunStatus.completed, 'Finished'),
      (AgentRunStatus.failed, 'Failed'),
    ]) {
      test('the run ends: "$body" takes its place', () async {
        final h = _Harness();
        addTearDown(h.dispose);
        await h.start([_run(AgentRunStatus.running)]);
        await h.emit([_run(AgentRunStatus.running, waiting: true)]);

        await h.emit([_run(status)]);

        expect(h.events, [
          'post:Needs your input:chat:7:70',
          'cancel:$attention1',
          'post:$body:chat:7:70',
        ]);
      });
    }

    test('the run ends with confirmable drafts still pending', () async {
      final h = _Harness();
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, draft: true)]);

      await h.emit([_run(AgentRunStatus.completed, draft: true)]);

      expect(h.events, [
        'post:Needs your input:chat:7:70',
        'cancel:$attention1',
        'post:Finished:chat:7:70',
      ]);
    });

    test('its conversation is deleted', () async {
      final h = _Harness();
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);

      // Deleting a chat detaches its runs rather than deleting them.
      await h.emit([
        _run(AgentRunStatus.running, waiting: true, conversationId: null),
      ]);
      await h.emit([
        _run(AgentRunStatus.running, waiting: true, conversationId: null),
      ]);

      expect(h.events, [
        'post:Needs your input:chat:7:70',
        'cancel:$attention1',
      ]);
    });

    test('the run is deleted', () async {
      final h = _Harness();
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running), _run2()]);
      await h.emit([_run(AgentRunStatus.running, waiting: true), _run2()]);

      await h.emit([_run2()]);
      await h.emit([_run2()]);

      expect(h.events, [
        'post:Needs your input:chat:7:70',
        'cancel:$attention1',
      ]);
    });
  });

  test('a request answered while none was shown cancels nothing', () async {
    final h = _Harness()..foreground = true;
    addTearDown(h.dispose);
    await h.start([_run(AgentRunStatus.running)]);
    await h.emit([_run(AgentRunStatus.running, waiting: true)]);
    await h.emit([_run(AgentRunStatus.running)]);
    await h.emit([_run(AgentRunStatus.completed)]);
    expect(h.events, isEmpty);
  });

  test('a new request in the same run is posted after the old one '
      'is withdrawn', () async {
    final h = _Harness();
    addTearDown(h.dispose);
    await h.start([_run(AgentRunStatus.running)]);
    await h.emit([_run(AgentRunStatus.running, waiting: true)]);
    await h.emit([_run(AgentRunStatus.running)]);
    await h.emit([_run(AgentRunStatus.running, waiting: true)]);
    await h.emit([_run(AgentRunStatus.running)]);
    expect(h.events, [
      'post:Needs your input:chat:7:70',
      'cancel:$attention1',
      'post:Needs your input:chat:7:70',
      'cancel:$attention1',
    ]);
  });

  group('on app start', () {
    test('clears orphaned requests and keeps everything else', () async {
      final h = _Harness()
        ..shown = [
          attention1,
          agentRunAttentionNotificationId('sync-gone'),
          agentRunAttentionNotificationId('sync-2'),
          // An unread result and another feature's notification stay.
          agentRunOutcomeNotificationId('sync-1'),
          0x50000001,
        ];
      addTearDown(h.dispose);

      await h.start([_run(AgentRunStatus.completed), _run2(waiting: true)]);

      expect(
        h.events,
        unorderedEquals([
          'cancel:$attention1',
          'cancel:${agentRunAttentionNotificationId('sync-gone')}',
        ]),
      );
    });

    test('withdraws the request of a failed run with an open draft and does '
        'not post it again when the user leaves', () async {
      final binding = TestWidgetsFlutterBinding.instance
        ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      addTearDown(
        () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
      );
      final h = _Harness()..shown = [attention1];
      addTearDown(h.dispose);

      await h.start([_run(AgentRunStatus.failed, draft: true)]);
      expect(h.events, ['cancel:$attention1']);

      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
      }
      await h.service.flushPendingNotifications();
      expect(h.events, ['cancel:$attention1']);
    });

    test('adopts a request that still waits so its answer withdraws it '
        '(provider rebuilt on a retained engine)', () async {
      final h = _Harness()..shown = [agentRunAttentionNotificationId('sync-2')];
      addTearDown(h.dispose);
      await h.start([_run2(waiting: true)]);
      expect(h.events, isEmpty);

      h.foreground = true;
      await h.emit([_run2()]);

      expect(h.events, ['cancel:${agentRunAttentionNotificationId('sync-2')}']);
    });

    test('without a notification listing, clears by watched run', () async {
      final h = _Harness()..shown = null;
      addTearDown(h.dispose);

      await h.start([_run(AgentRunStatus.completed), _run2(waiting: true)]);

      expect(h.events, ['cancel:$attention1']);
    });

    test('a failed listing falls back to clearing by watched run', () async {
      final h = _Harness()..listFails = true;
      addTearDown(h.dispose);

      await h.start([_run(AgentRunStatus.completed), _run2(waiting: true)]);

      expect(h.events, ['cancel:$attention1']);
    });
  });

  test('a failed cancel is logged and later runs still notify', () async {
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final h = _Harness()..cancelFails = true;
    addTearDown(h.dispose);
    await h.start([_run(AgentRunStatus.running), _run2()]);
    await h.emit([_run(AgentRunStatus.running, waiting: true), _run2()]);
    await h.emit([_run(AgentRunStatus.running), _run2()]);
    await h.emit([_run(AgentRunStatus.running), _run2(waiting: true)]);

    expect(h.events, [
      'post:Needs your input:chat:7:70',
      'post:Needs your input:agentRun:sync-2',
    ]);
    expect(
      logLines.where(
        (line) => line.contains('agent.run_notification_cleanup.degraded'),
      ),
      hasLength(1),
    );
    expect(
      logLines.where((line) => line.contains('run_notification_retract.ok')),
      isEmpty,
    );
  });

  test('failed withdrawal retries without another database emission', () async {
    final clock = ControlledDeadlineClock();
    await clock.run(() async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final h = _Harness();
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      h.cancelFails = true;
      h.foreground = true;
      await h.emit([_run(AgentRunStatus.running)]);
      expect(
        logs.any((line) => line.contains('run_notification_cleanup.degraded')),
        isTrue,
      );
      h.cancelFails = false;
      expect(h.events.where((event) => event.startsWith('cancel:')), isEmpty);
      clock.elapse(const Duration(milliseconds: 999));
      await h.service.flushPendingNotifications();
      expect(h.events.where((event) => event.startsWith('cancel:')), isEmpty);
      clock.elapse(const Duration(milliseconds: 1));
      await h.service.flushPendingNotifications();
      expect(h.events.last, 'cancel:$attention1');
      expect(
        logs.any((line) => line.contains('run_notification_retract.ok')),
        isTrue,
      );
      // Keep observing through 3.2 s, including the next backoff boundary.
      clock.elapse(const Duration(milliseconds: 2200));
      await h.service.flushPendingNotifications();
      expect(
        h.events.where((event) => event.startsWith('cancel:')),
        hasLength(1),
      );
      await h.dispose();
    });
  });

  test(
    'failed withdrawal is superseded by a newer request in its slot',
    () async {
      final clock = ControlledDeadlineClock();
      await clock.run(() async {
        final h = _Harness();
        addTearDown(h.dispose);
        await h.start([_run(AgentRunStatus.running)]);
        await h.emit([_run(AgentRunStatus.running, waiting: true)]);
        h.cancelFails = true;
        await h.emit([_run(AgentRunStatus.running)]);
        await h.emit([_run(AgentRunStatus.running, waiting: true)]);
        h.cancelFails = false;
        clock.elapse(const Duration(seconds: 2));
        await h.service.flushPendingNotifications();
        expect(h.events, [
          'post:Needs your input:chat:7:70',
          'post:Needs your input:chat:7:70',
        ]);
        await h.dispose();
      });
    },
  );

  test('timed-out withdrawal settles before the slot is reused', () async {
    final clock = ControlledDeadlineClock();
    await clock.run(() async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final h = _Harness();
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      final cancel = Completer<void>();
      h.cancelSettlement = cancel.future;
      final withdrawing = h.emit([_run(AgentRunStatus.running)]);
      await Future<void>.delayed(Duration.zero);
      clock.elapse(InteractionBudgets.storage);
      await withdrawing;
      expect(
        logs.any((line) => line.contains('bounded_operation.timed_out')),
        isTrue,
      );
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      expect(h.events, ['post:Needs your input:chat:7:70']);
      // The first retry still finds the cancellation in flight.
      clock.elapse(const Duration(seconds: 1));
      await h.service.flushPendingNotifications();
      expect(h.events, ['post:Needs your input:chat:7:70']);
      cancel.complete();
      await Future<void>.delayed(Duration.zero);
      // The next retry uses the two-second backoff.
      clock.elapse(const Duration(seconds: 2));
      await h.service.flushPendingNotifications();
      expect(h.events, [
        'post:Needs your input:chat:7:70',
        'cancel:$attention1',
        'post:Needs your input:chat:7:70',
      ]);
      clock.elapse(const Duration(seconds: 2));
      await h.service.flushPendingNotifications();
      expect(h.events, hasLength(3));
      await h.dispose();
    });
  });

  test('withdrawals log only a reason and a count', () async {
    const secretTitle = 'PRIVATE_RUN_TITLE_51c9';
    // Agent-category session lines drop fields, so read the console line.
    final logLines = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logLines.add(message);
    };
    addTearDown(() => debugPrint = originalDebugPrint);
    final h = _Harness();
    addTearDown(h.dispose);
    await h.start([_run(AgentRunStatus.running, title: secretTitle)]);
    await h.emit([
      _run(AgentRunStatus.running, waiting: true, title: secretTitle),
    ]);
    await h.emit([
      _run(
        AgentRunStatus.running,
        waiting: true,
        title: secretTitle,
        conversationId: null,
      ),
    ]);

    final lines = logLines
        .where((line) => line.contains('event=agent.run_notification_retract'))
        .toList();
    expect(lines, hasLength(1));
    expect(lines.single, contains('reason=chat_deleted count=1'));
    for (final line in logLines) {
      expect(line, isNot(contains(secretTitle)));
      expect(line, isNot(contains('sync-1')));
      expect(
        line,
        isNot(contains('${agentRunAttentionNotificationId('sync-1')}')),
      );
    }
  });

  test('the platform path keeps one slot per run and kind, '
      'even when deleting the chat changes the payload', () async {
    // Test isolates are per file, and no other test here uses the plugin.
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const channel = MethodChannel('dexterous.com/flutter/local_notifications');
    final calls = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments;
      switch (call.method) {
        case 'show':
          final map = args as Map;
          calls.add('show:${map['id']}:${map['body']}:${map['payload']}');
        case 'cancel':
          calls.add('cancel:${(args as Map)['id']}');
        case 'initialize':
          return true;
      }
      return null;
    });
    final runs = StreamController<List<AgentRun>>(sync: true);
    final taps = StreamController<String?>(sync: true);
    final service = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: (raw) => raw == null
          ? <String, dynamic>{}
          : (jsonDecode(raw) as Map).cast<String, dynamic>(),
      notificationTapPayloads: taps.stream,
      isForeground: () => false,
      isSupportedPlatform: () => true,
    );
    addTearDown(() async {
      await service.dispose();
      await runs.close();
      await taps.close();
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    });
    Future<void> emit(AgentRun run) async {
      runs.add([run]);
      await service.flushPendingNotifications();
    }

    await service.initialize();
    await emit(_run(AgentRunStatus.running));
    calls.clear(); // The startup sweep depends on the host OS.

    await emit(_run(AgentRunStatus.running, waiting: true));
    await emit(_run(AgentRunStatus.running));
    await emit(
      _run(AgentRunStatus.running, waiting: true, conversationId: null),
    );
    await emit(_run(AgentRunStatus.completed, conversationId: null));

    final outcome1 = agentRunOutcomeNotificationId('sync-1');
    expect(calls, [
      'show:$attention1:Needs your input:chat:7:70',
      'cancel:$attention1',
      'show:$attention1:Needs your input:agentRun:sync-1',
      'cancel:$attention1',
      'show:$outcome1:Finished:agentRun:sync-1',
    ]);
  });

  group('notification IDs', () {
    test('are pinned per run, so a later build withdraws what an earlier '
        'one posted', () {
      expect(agentRunOutcomeNotificationId('sync-1'), 0x42ca7fac);
      expect(agentRunAttentionNotificationId('sync-1'), 0x4aca7fac);
      expect(agentRunAttentionNotificationId('sync-1'), attention1);
    });

    test('keep requests apart from results and other features', () {
      for (final syncId in ['sync-1', 'sync-2', 'a' * 64, '']) {
        final outcome = agentRunOutcomeNotificationId(syncId);
        final attention = agentRunAttentionNotificationId(syncId);
        expect(isAgentRunAttentionNotificationId(attention), isTrue);
        expect(isAgentRunAttentionNotificationId(outcome), isFalse);
        for (final id in [outcome, attention]) {
          // Chat completions end at 0x3fffffff; reminders start at 0x50000000.
          expect(id, greaterThanOrEqualTo(0x40000000));
          expect(id, lessThan(0x50000000));
        }
      }
      expect(isAgentRunAttentionNotificationId(0x50000001), isFalse);
      expect(isAgentRunAttentionNotificationId(0x3fffffff), isFalse);
    });
  });
}

class _Harness {
  _Harness({Stream<String?>? taps}) {
    service = AgentRunNotificationService(
      runs: _runs.stream,
      decodeMetadata: (raw) => raw == null
          ? <String, dynamic>{}
          : (jsonDecode(raw) as Map).cast<String, dynamic>(),
      notify: (_, body, payload) async => events.add('post:$body:$payload'),
      cancelNotification: (id) async {
        if (cancelFails) throw StateError('injected cancel failure');
        await cancelSettlement;
        events.add('cancel:$id');
      },
      activeNotificationIds: () async {
        if (listFails) throw StateError('injected listing failure');
        return shown;
      },
      notificationTapPayloads: taps,
      isForeground: () => foreground,
      isSupportedPlatform: () => true,
    );
  }

  final _runs = StreamController<List<AgentRun>>(sync: true);
  late final AgentRunNotificationService service;
  final events = <String>[];
  Iterable<int>? shown = const [];
  var foreground = false;
  var listFails = false;
  var cancelFails = false;
  Future<void>? cancelSettlement;

  Future<void> start(List<AgentRun> runs) async {
    await service.initialize();
    await emit(runs);
  }

  Future<void> emit(List<AgentRun> runs) async {
    _runs.add(runs);
    await service.flushPendingNotifications();
  }

  Future<void> dispose() async {
    await service.dispose();
    await _runs.close();
  }
}

const _tools = {'agentRuntimeVersion': 2, 'v2ToolCallCount': 1};

/// The phone's run: a v2 chat turn whose web fetch waited for approval.
AgentRun _run(
  AgentRunStatus status, {
  bool waiting = false,
  bool draft = false,
  int? conversationId = 7,
  String title = 'Zadar Weather and Site Summary',
}) {
  final now = DateTime.now().toUtc();
  return AgentRun(
    id: 1,
    conversationId: conversationId,
    assistantMessageId: conversationId == null ? null : 70,
    title: title,
    query: 'Agent request (12 bytes)',
    runType: 'agent_v2',
    status: status,
    progressLabel: waiting
        ? AgentOrchestratorProgress.waitingForPermission
        : null,
    metadata: jsonEncode({
      ..._tools,
      if (draft) agentExternalActionDraftsMetadataKey: _pendingDraft(now),
    }),
    createdAt: now,
    updatedAt: now,
    syncId: 'sync-1',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

/// A second run without a chat, as started from the agent screen.
AgentRun _run2({bool waiting = false}) {
  final now = DateTime.now().toUtc();
  return AgentRun(
    id: 2,
    title: 'Background research',
    query: 'Agent request (9 bytes)',
    runType: 'research',
    status: AgentRunStatus.running,
    progressLabel: waiting
        ? AgentOrchestratorProgress.waitingForFeedback
        : null,
    createdAt: now,
    updatedAt: now,
    syncId: 'sync-2',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

/// An email the run drafted; it stays confirmable after the run finishes.
Map<String, dynamic> _pendingDraft(DateTime now) =>
    AgentExternalActionDraftState(
      drafts: [
        AgentExternalActionDraft.create(
          id: 'draft-1',
          confirmationToken: 'token-1',
          provider: 'Gmail',
          actionType: AgentExternalActionType.emailSend,
          targetSummary: 'One recipient',
          riskLevel: AgentExternalActionRiskLevel.medium,
          sanitizedPayloadSummary: 'Weather summary',
          createdAt: now,
          expiresAt: now.add(const Duration(hours: 1)),
        ),
      ],
    ).toJson();
