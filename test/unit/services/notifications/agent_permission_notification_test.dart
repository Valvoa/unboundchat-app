// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/notifications/agent_permission_notification.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late AgentRunRepository repository;
  late AgentPermissionService permissions;
  late AgentRun run;
  late Map<String, dynamic> metadata;
  late AgentPermissionNotificationBinding binding;
  late bool current;
  late bool actionsAllowed;
  final now = DateTime.now();

  setUp(() async {
    db = createTestDatabase();
    repository = AgentRunRepository(db);
    permissions = AgentPermissionService(repository);
    current = actionsAllowed = true;
    metadata = {
      agentPermissionsMetadataKey: AgentPermissionState(
        askFirst: AgentPermissionCategory.values.toSet(),
        autonomy: AgentAutonomyMode.askEveryTime,
        pendingRequests: [
          AgentPermissionRequest(
            category: AgentPermissionCategory.urlFetch,
            capabilityName: 'agent_fetch_url',
            requestedAt: now,
          ),
        ],
      ).toJson(),
    };
    run = await repository.createRun(
      query: '',
      title: 'Page',
      runType: 'agent_v2',
      metadata: metadata,
    );
    await repository.updateRun(
      id: run.id,
      status: AgentRunStatus.running,
      progressLabel: 'waiting_for_permission',
    );
    run = await repository.getRun(run.id);
    binding = AgentPermissionNotificationBinding.fromRun(run, metadata)!;
  });
  tearDown(() => db.close());

  Future<bool> answer({bool allow = true}) => answerAgentPermissionNotification(
    database: db,
    repository: repository,
    permissions: permissions,
    binding: binding,
    allow: allow,
    isCurrent: () => current,
    actionsAllowed: () => actionsAllowed,
  );

  Future<AgentPermissionState> state() async =>
      AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata((await repository.getRun(run.id)).metadata),
      );

  for (final allow in [true, false]) {
    test(
      '${allow ? 'Allow' : 'Deny'} changes exact request and wakes live watcher',
      () async {
        final other = await repository.createRun(
          query: '',
          title: 'Other',
          metadata: metadata,
        );
        final changed = repository
            .watchRun(run.id)
            .firstWhere(
              (row) =>
                  row != null &&
                  AgentPermissionState.fromRunMetadata(
                    repository.decodeMetadata(row.metadata),
                  ).pendingRequests.isEmpty,
            );
        expect(await answer(allow: allow), isTrue);
        await changed;
        expect((await state()).pendingRequests, isEmpty);
        expect(
          (await state()).decisionFor(AgentPermissionCategory.urlFetch),
          allow ? AgentPermissionDecision.allow : AgentPermissionDecision.deny,
        );
        final untouched = AgentPermissionState.fromRunMetadata(
          repository.decodeMetadata(
            (await repository.getRun(other.id)).metadata,
          ),
        );
        expect(untouched.pendingRequests, hasLength(1));
        expect(
          await answer(allow: !allow),
          isFalse,
          reason: 'duplicate tap is stale',
        );
      },
    );
  }

  test(
    'a repeated request with a new timestamp cannot use an old action',
    () async {
      final replacement = AgentPermissionState(
        askFirst: AgentPermissionCategory.values.toSet(),
        autonomy: AgentAutonomyMode.askEveryTime,
        pendingRequests: [
          AgentPermissionRequest(
            category: AgentPermissionCategory.urlFetch,
            capabilityName: 'agent_fetch_url',
            requestedAt: now.add(const Duration(seconds: 1)),
          ),
        ],
      );
      await repository.updateMetadata(
        id: run.id,
        update: (data) => {
          ...data,
          agentPermissionsMetadataKey: replacement.toJson(),
        },
      );
      expect(await answer(), isFalse);
      expect((await state()).pendingRequests, hasLength(1));
    },
  );

  test('a different request key cannot use an old action', () async {
    final replacement = AgentPermissionState(
      askFirst: AgentPermissionCategory.values.toSet(),
      autonomy: AgentAutonomyMode.askEveryTime,
      pendingRequests: [
        AgentPermissionRequest(
          category: AgentPermissionCategory.urlFetch,
          capabilityName: 'agent_browser_navigate',
          requestedAt: now,
        ),
      ],
    );
    await repository.updateMetadata(
      id: run.id,
      update: (data) => {
        ...data,
        agentPermissionsMetadataKey: replacement.toJson(),
      },
    );
    expect(await answer(), isFalse);
  });

  for (final status in [
    AgentRunStatus.completed,
    AgentRunStatus.failed,
    AgentRunStatus.cancelled,
  ]) {
    test('ended run $status ignores old actions', () async {
      await repository.updateRun(id: run.id, status: status);
      expect(await answer(), isFalse);
      expect((await state()).pendingRequests, hasLength(1));
    });
  }

  test('a changed attention state ignores old actions', () async {
    await repository.updateRun(
      id: run.id,
      progressLabel: 'waiting_for_feedback',
    );
    expect(await answer(), isFalse);
  });

  test('expired requests ignore old actions', () async {
    final pending =
        (metadata[agentPermissionsMetadataKey] as Map)['pending'] as List;
    (pending.single as Map)['expiresAt'] = DateTime.now()
        .subtract(const Duration(seconds: 1))
        .toUtc()
        .toIso8601String();
    await repository.updateMetadata(id: run.id, update: (_) => metadata);
    expect(await answer(), isFalse);
    expect((await state()).grants, isEmpty);
  });

  test('account switch refuses the answer', () async {
    current = false;
    expect(await answer(), isFalse);
    expect((await state()).pendingRequests, hasLength(1));
  });

  test('App Lock refuses both Allow and Deny, including old buttons', () async {
    actionsAllowed = false;
    expect(await answer(), isFalse);
    expect(await answer(allow: false), isFalse);
    expect((await state()).pendingRequests, hasLength(1));
  });

  test('lock change during the decision rolls back the grant', () async {
    permissions = _LockAfterAnswer(repository, () => actionsAllowed = false);
    expect(await answer(), isFalse);
    expect((await state()).pendingRequests, hasLength(1));
    expect((await state()).grants, isEmpty);
  });

  test(
    'questions, multiple choices, and multiple requests have no binding',
    () {
      final question = AgentPermissionState(
        askFirst: AgentPermissionCategory.values.toSet(),
        autonomy: AgentAutonomyMode.askEveryTime,
        pendingRequests: [
          AgentPermissionRequest(
            category: AgentPermissionCategory.workspaceMetadataList,
            capabilityName: 'agent_ask_user',
            requestedAt: now,
          ),
        ],
      );
      expect(
        AgentPermissionNotificationBinding.fromRun(run, {
          agentPermissionsMetadataKey: question.toJson(),
        }),
        isNull,
      );
      final multiple = AgentPermissionState(
        askFirst: AgentPermissionCategory.values.toSet(),
        pendingRequests: [
          ...(AgentPermissionState.fromRunMetadata(metadata).pendingRequests),
          AgentPermissionRequest(
            category: AgentPermissionCategory.browserInspect,
            capabilityName: 'agent_browser_inspect',
            requestedAt: now,
          ),
        ],
      );
      expect(
        AgentPermissionNotificationBinding.fromRun(run, {
          agentPermissionsMetadataKey: multiple.toJson(),
        }),
        isNull,
      );
    },
  );

  test('external action drafts need in-app review', () {
    final draft = AgentExternalActionDraft(
      id: 'draft',
      provider: 'mail',
      actionType: AgentExternalActionType.emailSend,
      targetSummary: 'Target',
      sanitizedPayloadSummary: 'Review message',
      riskLevel: AgentExternalActionRiskLevel.high,
      status: AgentExternalActionDraftStatus.pending,
      confirmationToken: 'confirm',
      createdAt: now,
      expiresAt: now.add(const Duration(minutes: 5)),
    );
    final data = {
      ...metadata,
      agentExternalActionDraftsMetadataKey: AgentExternalActionDraftState(
        drafts: [draft],
      ).toJson(),
    };
    expect(AgentPermissionNotificationBinding.fromRun(run, data), isNull);
  });

  test(
    'child approval stays on the child and never grants the parent',
    () async {
      final parent = run;
      final child = await repository.createRun(
        query: '',
        title: 'Child',
        parentRunId: parent.id,
        runType: 'agent_v2_child',
        metadata: metadata,
      );
      await repository.updateRun(
        id: child.id,
        status: AgentRunStatus.running,
        progressLabel: 'waiting_for_permission',
      );
      run = await repository.getRun(child.id);
      binding = AgentPermissionNotificationBinding.fromRun(run, metadata)!;
      expect(await answer(), isTrue);
      expect((await state()).pendingRequests, isEmpty);
      expect(
        AgentPermissionState.fromRunMetadata(
          repository.decodeMetadata(
            (await repository.getRun(parent.id)).metadata,
          ),
        ).pendingRequests,
        hasLength(1),
      );
    },
  );

  test('child approval fails closed when its parent has ended', () async {
    final parent = run;
    final child = await repository.createRun(
      query: '',
      title: 'Child',
      parentRunId: parent.id,
      runType: 'agent_v2_child',
      metadata: metadata,
    );
    await repository.updateRun(
      id: child.id,
      status: AgentRunStatus.running,
      progressLabel: 'waiting_for_permission',
    );
    await repository.updateRun(id: parent.id, status: AgentRunStatus.completed);
    run = await repository.getRun(child.id);
    binding = AgentPermissionNotificationBinding.fromRun(run, metadata)!;
    expect(await answer(), isFalse);
    expect((await state()).pendingRequests, hasLength(1));
  });

  test(
    'scoped page approval follows the same exact-payload permission API',
    () async {
      final scope = 'a' * 64;
      metadata = {
        agentPermissionsMetadataKey: AgentPermissionState(
          autonomy: AgentAutonomyMode.semiAutonomous,
          pendingRequests: [
            AgentPermissionRequest(
              category: AgentPermissionCategory.urlFetch,
              capabilityName: 'agent_fetch_url',
              scope: scope,
              requestedAt: now,
            ),
          ],
        ).toJson(),
        AgentPermissionService.egressPreviewMetadataKey: {
          'scope': scope,
          'pageRead': true,
          'destination': 'example.com',
          'action': 'agent_fetch_url',
          'payload': '',
          'bytes': 0,
          'truncated': false,
        },
      };
      await repository.updateMetadata(id: run.id, update: (_) => metadata);
      run = await repository.getRun(run.id);
      binding = AgentPermissionNotificationBinding.fromRun(run, metadata)!;
      expect(await answer(), isTrue);
      expect(
        (await state()).decisionForScope(
          AgentPermissionCategory.urlFetch,
          scope,
        ),
        AgentPermissionDecision.allow,
      );
      expect((await state()).pendingRequests, isEmpty);
    },
  );

  test('payload review and incomplete page previews stay in-app', () {
    final scope = 'a' * 64;
    final data = {
      agentPermissionsMetadataKey: AgentPermissionState(
        pendingRequests: [
          AgentPermissionRequest(
            category: AgentPermissionCategory.urlFetch,
            capabilityName: 'agent_fetch_url',
            scope: scope,
            requestedAt: now,
          ),
        ],
      ).toJson(),
      AgentPermissionService.egressPreviewMetadataKey: {
        'scope': scope,
        'pageRead': false,
        'destination': 'example.com',
        'action': 'agent_fetch_url',
        'payload': '',
        'bytes': 0,
        'truncated': false,
      },
    };
    expect(AgentPermissionNotificationBinding.fromRun(run, data), isNull);
    (data[AgentPermissionService.egressPreviewMetadataKey] as Map)['pageRead'] =
        true;
    (data[AgentPermissionService.egressPreviewMetadataKey] as Map).remove(
      'payload',
    );
    expect(AgentPermissionNotificationBinding.fromRun(run, data), isNull);
  });

  test('binding round trips with no raw request scope', () {
    final parsed = AgentPermissionNotificationBinding.parse(
      binding.actionId(allow: true),
    )!;
    expect(parsed.allow, isTrue);
    expect(binding.matches(parsed.binding), isTrue);
    expect(binding.actionId(allow: true), isNot(contains('agent_fetch_url')));
    expect(
      AgentPermissionNotificationBinding.parse('agentPermission:allow:broken'),
      isNull,
    );
    expect(
      AgentPermissionNotificationBinding.parse('agentPermission:maybe:broken'),
      isNull,
    );
  });
}

class _LockAfterAnswer extends AgentPermissionService {
  _LockAfterAnswer(super.repository, this.lock);
  final void Function() lock;

  @override
  Future<AgentPermissionUpdateResult> allowOnceForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    final result = await super.allowOnceForRun(
      runId: runId,
      category: category,
      scope: scope,
    );
    lock();
    return result;
  }
}
