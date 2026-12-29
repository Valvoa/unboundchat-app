// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_notification_ids.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/notifications/agent_notification_action_bridge.dart';
import 'package:unboundchat/services/notifications/agent_permission_notification.dart';

import '../../../helpers/test_database.dart';

class _Notifications extends Mock implements FlutterLocalNotificationsPlugin {
  final shown = <NotificationDetails>[];
  final canceled = <int>[];
  DidReceiveBackgroundNotificationResponseCallback? background;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    background = onDidReceiveBackgroundNotificationResponse;
    return true;
  }

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async => null;

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    shown.add(notificationDetails!);
  }

  @override
  Future<void> cancel({required int id, String? tag}) async => canceled.add(id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase database;
  late AgentRunRepository repository;
  late AgentPermissionService permissions;
  late StreamController<List<AgentRun>> runs;
  late AgentRunNotificationService service;
  late _Notifications native;
  late AgentRun run;
  late DateTime requestedAt;
  late bool actionsAllowed;
  late bool nativeTokensSafe;
  late bool failAnswer;
  late List<String> opened;

  Map<String, dynamic> metadata({
    String capability = 'agent_fetch_url',
    bool multiple = false,
  }) => {
    agentPermissionsMetadataKey: AgentPermissionState(
      askFirst: AgentPermissionCategory.values.toSet(),
      autonomy: AgentAutonomyMode.askEveryTime,
      pendingRequests: [
        AgentPermissionRequest(
          category: AgentPermissionCategory.urlFetch,
          capabilityName: capability,
          requestedAt: requestedAt,
        ),
        if (multiple)
          AgentPermissionRequest(
            category: AgentPermissionCategory.browserInspect,
            capabilityName: 'agent_browser_inspect',
            requestedAt: requestedAt,
          ),
      ],
    ).toJson(),
  };

  Future<void> emit() async {
    run = await repository.getRun(run.id);
    runs.add([run]);
    await service.flushPendingNotifications();
  }

  Future<void> request({
    String capability = 'agent_fetch_url',
    bool multiple = false,
  }) async {
    await repository.updateRun(
      id: run.id,
      progressLabel: 'waiting_for_permission',
      metadata: metadata(capability: capability, multiple: multiple),
    );
    await emit();
  }

  Future<AgentPermissionState> state() async =>
      AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata((await repository.getRun(run.id)).metadata),
      );

  setUp(() async {
    database = createTestDatabase();
    repository = AgentRunRepository(database);
    permissions = AgentPermissionService(repository);
    runs = StreamController<List<AgentRun>>(sync: true);
    native = _Notifications();
    actionsAllowed = true;
    nativeTokensSafe = true;
    failAnswer = false;
    requestedAt = DateTime.now();
    opened = [];
    service = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: (raw) =>
          raw == null ? {} : (jsonDecode(raw) as Map).cast<String, dynamic>(),
      notifications: native,
      notificationTapPayloads: const Stream.empty(),
      isForeground: () => false,
      isSupportedPlatform: () => true,
      permissionActionsAllowed: () => actionsAllowed,
      preparePermissionActions: (_) async => nativeTokensSafe,
      permissionActionLabels: () =>
          (allow: 'Translated Allow', deny: 'Translated Deny'),
      answerPermission: (binding, allow) {
        if (failAnswer) throw StateError('Injected storage failure');
        return answerAgentPermissionNotification(
          database: database,
          repository: repository,
          permissions: permissions,
          binding: binding,
          allow: allow,
          isCurrent: () => true,
          actionsAllowed: () => actionsAllowed,
        );
      },
    );
    service.tappedRunSyncIds.listen(opened.add);
    await service.initialize();
    run = await repository.createRun(
      query: '',
      title: 'Read a page',
      runType: 'agent_v2',
    );
    await repository.updateRun(id: run.id, status: AgentRunStatus.running);
    await emit();
    native.canceled.clear();
  });
  tearDown(() async {
    await service.dispose();
    await runs.close();
    await database.close();
  });

  test('single permission notification has two background actions', () async {
    await request();
    final actions = native.shown.single.android!.actions!;
    expect(actions, hasLength(2));
    expect(actions.map((action) => action.title), [
      'Translated Allow',
      'Translated Deny',
    ]);
    expect(
      actions.every(
        (action) => !action.showsUserInterface && !action.cancelNotification,
      ),
      isTrue,
    );
    expect(native.background, isNotNull);
  });

  for (final allow in [true, false]) {
    test(
      '${allow ? 'Allow' : 'Deny'} answers exact request and withdraws without navigation',
      () async {
        await request();
        final other = await repository.createRun(
          query: '',
          title: 'Other',
          metadata: metadata(),
        );
        final actionId =
            native.shown.single.android!.actions![allow ? 0 : 1].id;
        expect(
          await forwardAgentNotificationAction(
            NotificationResponse(
              id: agentRunAttentionNotificationId(run.syncId!),
              actionId: actionId,
              notificationResponseType:
                  NotificationResponseType.selectedNotificationAction,
            ),
          ),
          isTrue,
        );
        expect((await state()).pendingRequests, isEmpty);
        expect(
          (await state()).decisionFor(AgentPermissionCategory.urlFetch),
          allow ? AgentPermissionDecision.allow : AgentPermissionDecision.deny,
        );
        expect(
          native.canceled,
          contains(agentRunAttentionNotificationId(run.syncId!)),
        );
        expect(
          AgentPermissionState.fromRunMetadata(
            repository.decodeMetadata(
              (await repository.getRun(other.id)).metadata,
            ),
          ).pendingRequests,
          hasLength(1),
        );
        expect(opened, isEmpty);
        await service.handlePermissionAction(
          actionId,
          agentRunAttentionNotificationId(run.syncId!),
        );
        expect(
          (await state()).decisionFor(AgentPermissionCategory.urlFetch),
          allow ? AgentPermissionDecision.allow : AgentPermissionDecision.deny,
        );
      },
    );
  }

  test('a stale action is a no-op and withdraws the notification', () async {
    await request();
    final old = native.shown.single.android!.actions!.first.id;
    requestedAt = requestedAt.add(const Duration(seconds: 1));
    await request();
    expect(
      native.shown,
      hasLength(2),
      reason: 'same-kind next request gets a fresh action',
    );
    native.canceled.clear();
    await service.handlePermissionAction(
      old,
      agentRunAttentionNotificationId(run.syncId!),
    );
    expect((await state()).pendingRequests, hasLength(1));
    expect((await state()).grants, isEmpty);
    expect(native.canceled, [agentRunAttentionNotificationId(run.syncId!)]);
    expect(opened, isEmpty);
  });

  test(
    'a storage error keeps the unanswered notification available to retry',
    () async {
      await request();
      failAnswer = true;
      final action = native.shown.single.android!.actions!.first.id;
      await service.handlePermissionAction(
        action,
        agentRunAttentionNotificationId(run.syncId!),
      );
      expect((await state()).pendingRequests, hasLength(1));
      expect(native.canceled, isEmpty);
      failAnswer = false;
      await service.handlePermissionAction(
        action,
        agentRunAttentionNotificationId(run.syncId!),
      );
      expect((await state()).pendingRequests, isEmpty);
      expect(native.canceled, hasLength(1));
    },
  );

  test('wrong notification ID cannot answer another run', () async {
    await request();
    final old = native.shown.single.android!.actions!.first.id;
    await service.handlePermissionAction(
      old,
      agentRunAttentionNotificationId('other-run'),
    );
    expect((await state()).pendingRequests, hasLength(1));
    expect(native.canceled, isEmpty);
  });

  test(
    'missing native token invalidation keeps unsafe buttons hidden',
    () async {
      nativeTokensSafe = false;
      await request();
      expect(native.shown.single.android!.actions, isNull);
    },
  );

  test('App Lock hides both buttons', () async {
    actionsAllowed = false;
    await request();
    expect(native.shown.single.android!.actions, isNull);
  });

  test('App Lock enabled after posting refuses old buttons', () async {
    await request();
    final actions = native.shown.single.android!.actions!;
    actionsAllowed = false;
    for (final action in actions) {
      await service.handlePermissionAction(
        action.id,
        agentRunAttentionNotificationId(run.syncId!),
      );
    }
    expect((await state()).pendingRequests, hasLength(1));
    expect((await state()).grants, isEmpty);
    expect(native.canceled, hasLength(2));
    expect(opened, isEmpty);
  });

  test('typed or choice questions stay tap-to-open', () async {
    await request(capability: 'agent_ask_user');
    expect(native.shown.single.android!.actions, isNull);
  });

  test('multiple requests stay tap-to-open', () async {
    await request(multiple: true);
    expect(native.shown.single.android!.actions, isNull);
  });

  test('terminal notifications have no permission buttons', () async {
    await repository.updateRun(
      id: run.id,
      status: AgentRunStatus.completed,
      metadata: {'v2ToolCallCount': 1},
    );
    await emit();
    expect(native.shown.single.android!.actions, isNull);
  });
}
