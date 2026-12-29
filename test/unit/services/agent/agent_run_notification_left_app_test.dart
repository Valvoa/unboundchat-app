// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/native_dialog_scope.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_models.dart';
import 'package:unboundchat/services/agent/agent_run_notification_ids.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

/// N24 (phone check 1.5.158, 3.2): the approval card was on screen when
/// the user pressed Home, and no "Needs your input" followed. Only a request
/// that arrived in the background was posted.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final attention1 = agentRunAttentionNotificationId('sync-1');
  const needsInput = 'post:Needs your input:chat:7:70';

  // The lifecycle state is global to the binding; every test starts on
  // screen.
  setUp(
    () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
  );
  tearDown(
    () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
  );

  group('a request already on screen', () {
    test('is posted when the app is left (N24)', () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      expect(h.events, isEmpty, reason: 'the card is on screen');

      await h.pressHome();

      expect(h.events, [needsInput]);
    });

    test('is not posted again when the app is left again', () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      await h.pressHome();

      await h.reopen();
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      await h.pressHome();
      await h.reopen();
      await h.pressHome();

      expect(h.events, [needsInput]);
    });

    test('is not posted for the notification shade alone', () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);

      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await h.flush();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await h.flush();
      expect(h.events, isEmpty);

      await h.pressHome();
      expect(h.events, [needsInput]);
    });

    test('posts nothing when answered before the app is left', () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      await h.emit([_run(AgentRunStatus.running)]);

      await h.pressHome();

      expect(h.events, isEmpty);
    });

    test('is withdrawn when answered after the app was left', () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      await h.pressHome();

      await h.reopen();
      await h.emit([_run(AgentRunStatus.running)]);

      expect(h.events, [needsInput, 'cancel:$attention1']);
    });

    test('is withdrawn when the run ends in the background', () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      await h.pressHome();

      await h.emit([_run(AgentRunStatus.failed)]);

      expect(h.events, [
        needsInput,
        'cancel:$attention1',
        'post:Failed:chat:7:70',
      ]);
    });

    test('is not posted with run notifications turned off', () async {
      final h = _Harness(binding)..enabled = false;
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);

      await h.pressHome();
      expect(h.events, isEmpty);

      // Turned back on in the app: the request still waits, unposted.
      await h.reopen();
      h.enabled = true;
      await h.pressHome();
      expect(h.events, [needsInput]);
    });

    test('is never posted for a background learning run', () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running, runType: 'agent_v2_review')]);
      await h.emit([
        _run(AgentRunStatus.running, waiting: true, runType: 'agent_v2_review'),
      ]);

      await h.pressHome();

      expect(h.events, isEmpty);
    });
  });

  test('a request posted in the background is not repeated when the app '
      'is left again', () async {
    final h = _Harness(binding);
    addTearDown(h.dispose);
    await h.start([_run(AgentRunStatus.running)]);
    await h.pressHome();
    await h.emit([_run(AgentRunStatus.running, waiting: true)]);
    expect(h.events, [needsInput]);

    await h.reopen();
    await h.pressHome();

    expect(h.events, [needsInput]);
  });

  test('a new request in the same run is posted again', () async {
    final h = _Harness(binding);
    addTearDown(h.dispose);
    await h.start([_run(AgentRunStatus.running)]);
    await h.emit([_run(AgentRunStatus.running, waiting: true)]);
    await h.pressHome();

    // Answered, then the same kind of question again.
    await h.reopen();
    await h.emit([_run(AgentRunStatus.running)]);
    await h.emit([_run(AgentRunStatus.running, waiting: true)]);
    await h.pressHome();
    expect(h.events, [needsInput, 'cancel:$attention1', needsInput]);

    // The approval led to a draft that now waits for confirmation.
    await h.reopen();
    await h.emit([_run(AgentRunStatus.running, draft: true)]);
    await h.pressHome();
    expect(h.events, [
      needsInput,
      'cancel:$attention1',
      needsInput,
      needsInput,
    ]);
  });

  test('returning to the app posts nothing, even for a request whose '
      'notification failed', () async {
    final h = _Harness(binding);
    addTearDown(h.dispose);
    await h.start([_run(AgentRunStatus.running)]);
    await h.pressHome();
    h.notifyFails = true;
    await h.emit([_run(AgentRunStatus.running, waiting: true)]);
    h.notifyFails = false;

    // Android reports `inactive` (through `hidden`) before the window has
    // focus again.
    await h.reopen();
    expect(h.events, isEmpty);

    await h.pressHome();
    expect(h.events, [needsInput], reason: 'the next exit retries it');
  });

  test(
    'desktop: losing window focus posts it once',
    () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);

      // Desktop keeps `resumed` behind another window; focus is what counts.
      h.focused = false;
      await h.windowEvent('blur');
      expect(h.events, [needsInput]);

      h.focused = true;
      await h.windowEvent('focus');
      h.focused = false;
      await h.windowEvent('blur');
      expect(h.events, [needsInput]);
    },
    skip: !(Platform.isLinux || Platform.isMacOS || Platform.isWindows),
  );

  test(
    'desktop: our native dialog is not leaving, including a new wait',
    () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      final closed = Completer<void>();
      final dialog = NativeDialogScope.run(() => closed.future);
      addTearDown(() async {
        if (!closed.isCompleted) closed.complete();
        await dialog;
      });
      h.focused = false;
      await h.windowEvent('blur');
      expect(
        h.events,
        isEmpty,
        reason: 'our dialog must not post Needs your input',
      );

      // A request arriving while the native dialog is open is still in-app.
      await h.emit([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      expect(h.events, isEmpty);
      h.focused = true;
      await h.windowEvent('focus');
      closed.complete();
      await dialog;

      h.focused = false;
      await h.windowEvent('blur');
      expect(h.events, [
        needsInput,
      ], reason: 'a real leave must still announce');
    },
    skip: !(Platform.isLinux || Platform.isMacOS || Platform.isWindows),
  );

  test(
    'desktop: hiding the app still notifies while a native dialog is open',
    () async {
      final h = _Harness(binding);
      addTearDown(h.dispose);
      await h.start([_run(AgentRunStatus.running)]);
      await h.emit([_run(AgentRunStatus.running, waiting: true)]);
      await NativeDialogScope.run(() async {
        h.focused = false;
        await h.windowEvent('blur');
        expect(h.events, isEmpty);
        await h.pressHome();
        expect(h.events, [needsInput]);
      });
    },
    skip: !(Platform.isLinux || Platform.isMacOS || Platform.isWindows),
  );

  test('logs only the surface and why it was posted', () async {
    const secretTitle = 'PRIVATE_RUN_TITLE_24af';
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final h = _Harness(binding);
    addTearDown(h.dispose);
    await h.start([_run(AgentRunStatus.running, title: secretTitle)]);
    await h.emit([
      _run(AgentRunStatus.running, waiting: true, title: secretTitle),
    ]);

    await h.pressHome();

    final lines = logLines
        .where((line) => line.contains('event=ui.notification_delivery.'))
        .toList();
    expect(lines, hasLength(1));
    expect(lines.single, contains('notification_delivery.ok'));
    expect(lines.single, contains('surface=agent_run'));
    expect(lines.single, contains('trigger=left_app'));
    for (final line in logLines) {
      expect(line, isNot(contains(secretTitle)));
      expect(line, isNot(contains('sync-1')));
    }
  });

  test('the platform path posts it exactly like a request that arrived '
      'in the background', () async {
    // Test isolates are per file, and no other test here uses the plugin.
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const channel = MethodChannel('dexterous.com/flutter/local_notifications');
    final shown = <Map<Object?, Object?>>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'show':
          shown.add(call.arguments as Map<Object?, Object?>);
        case 'initialize':
          return true;
      }
      return null;
    });
    final runs = StreamController<List<AgentRun>>(sync: true);
    final service = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: _decode,
      notificationTapPayloads: const Stream<String?>.empty(),
      isForeground: () => binding.lifecycleState == AppLifecycleState.resumed,
      isSupportedPlatform: () => true,
    );
    addTearDown(() async {
      await service.dispose();
      await runs.close();
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    });
    final h = _ServiceLifecycle(binding, service);
    Future<void> emit(List<AgentRun> list) async {
      runs.add(list);
      await service.flushPendingNotifications();
    }

    await service.initialize();
    await emit([_run(AgentRunStatus.running), _run2()]);
    // The first run's request arrives in the background...
    await h.pressHome();
    await emit([_run(AgentRunStatus.running, waiting: true), _run2()]);
    await h.reopen();
    // ...and the second one's while its card is on screen.
    await emit([
      _run(AgentRunStatus.running, waiting: true),
      _run2(waiting: true),
    ]);
    await h.pressHome();

    expect(
      [
        for (final call in shown)
          '${call['id']}:${call['body']}:${call['payload']}',
      ],
      [
        '$attention1:Needs your input:chat:7:70',
        '${agentRunAttentionNotificationId('sync-2')}:Needs your input:'
            'agentRun:sync-2',
      ],
    );
    final details = shown.first['platformSpecifics']! as Map<Object?, Object?>;
    expect(details['channelId'], agentRunNotificationChannelId);
    expect(
      shown.last['platformSpecifics'],
      details,
      reason: 'same channel, grouping, importance and auto-cancel',
    );
  });
}

/// Lifecycle moves as Android reports them, each message processed before
/// the next arrives.
mixin _Lifecycle {
  TestWidgetsFlutterBinding get binding;

  Future<void> flush();

  /// Home: the window loses focus, then the activity stops.
  Future<void> pressHome() async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await flush();
    binding
      ..handleAppLifecycleStateChanged(AppLifecycleState.hidden)
      ..handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await flush();
  }

  /// Back to the app: `inactive` arrives before the window has focus.
  Future<void> reopen() async {
    binding
      ..handleAppLifecycleStateChanged(AppLifecycleState.hidden)
      ..handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await flush();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await flush();
  }
}

class _ServiceLifecycle with _Lifecycle {
  _ServiceLifecycle(this.binding, this.service);

  @override
  final TestWidgetsFlutterBinding binding;
  final AgentRunNotificationService service;

  @override
  Future<void> flush() => service.flushPendingNotifications();
}

class _Harness with _Lifecycle {
  _Harness(this.binding) {
    service = AgentRunNotificationService(
      runs: _runs.stream,
      decodeMetadata: _decode,
      notify: (_, body, payload) async {
        if (notifyFails) throw StateError('injected delivery failure');
        events.add('post:$body:$payload');
      },
      cancelNotification: (id) async => events.add('cancel:$id'),
      activeNotificationIds: () async => const <int>[],
      // Mobile is in the foreground only while resumed; a desktop window
      // also needs focus.
      isForeground: () =>
          focused && binding.lifecycleState == AppLifecycleState.resumed,
      isSupportedPlatform: () => true,
      notificationsEnabled: () => enabled,
    );
  }

  @override
  final TestWidgetsFlutterBinding binding;
  final _runs = StreamController<List<AgentRun>>(sync: true);
  late final AgentRunNotificationService service;
  final events = <String>[];
  var focused = true;
  var enabled = true;
  var notifyFails = false;

  @override
  Future<void> flush() => service.flushPendingNotifications();

  Future<void> start(List<AgentRun> runs) async {
    await service.initialize();
    await emit(runs);
  }

  Future<void> emit(List<AgentRun> runs) async {
    _runs.add(runs);
    await flush();
  }

  /// A window_manager event, as the desktop embedder sends it.
  Future<void> windowEvent(String name) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'window_manager',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('onEvent', {'eventName': name}),
          ),
          (_) {},
        );
    await flush();
  }

  Future<void> dispose() async {
    await service.dispose();
    await _runs.close();
  }
}

Map<String, dynamic> _decode(String? raw) => raw == null
    ? <String, dynamic>{}
    : (jsonDecode(raw) as Map).cast<String, dynamic>();

const _tools = {'agentRuntimeVersion': 2, 'v2ToolCallCount': 1};

/// The phone's run: a v2 chat turn whose web fetch waited for approval.
AgentRun _run(
  AgentRunStatus status, {
  bool waiting = false,
  bool draft = false,
  String runType = 'agent_v2',
  String title = 'Zadar Weather and Site Summary',
}) {
  final now = DateTime.now().toUtc();
  return AgentRun(
    id: 1,
    conversationId: 7,
    assistantMessageId: 70,
    title: title,
    query: 'Agent request (12 bytes)',
    runType: runType,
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

/// An email the run drafted; it waits for the user's confirmation.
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
