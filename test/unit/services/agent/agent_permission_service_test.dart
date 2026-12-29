// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_private_context.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/services/mcp/mcp_http_client.dart';

import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

import '../../../helpers/test_database.dart';

class _Browser extends Fake implements AgentBrowserSessionService {}

/// Categories that stay behind an explicit confirmation by default: the
/// irreversible external actions.
const _defaultAskFirstCategories = <AgentPermissionCategory>[
  AgentPermissionCategory.connectorExternalWrite,
  AgentPermissionCategory.browserSubmit,
];

final _defaultAutomaticCategories = AgentPermissionCategory.values
    .where((category) => !_defaultAskFirstCategories.contains(category))
    .toList(growable: false);

/// Categories introduced by permission-state version 2; legacy v1 metadata
/// must not be able to decide these.
const _newSensitivePermissionCategories = <AgentPermissionCategory>[
  AgentPermissionCategory.connectorMetadataRead,
  AgentPermissionCategory.connectorContentRead,
  AgentPermissionCategory.connectorExternalWrite,
  AgentPermissionCategory.browserInspect,
  AgentPermissionCategory.browserInteract,
  AgentPermissionCategory.browserSubmit,
  AgentPermissionCategory.ocrImageExtraction,
  AgentPermissionCategory.memoryRead,
  AgentPermissionCategory.memoryWrite,
];

void main() {
  late AppDatabase db;
  late AgentRunRepository repository;
  late AgentPermissionService service;
  late AgentRun run;

  test(
    'MCP admission reads current autonomy instead of the seeded copy',
    () async {
      final settings = _CurrentSettingsResolver();
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(_GuestIdentity.new),
          agentRunRepositoryProvider.overrideWithValue(repository),
          conversationRepositoryProvider.overrideWithValue(
            _ConversationReader(db),
          ),
          agentChatSettingsResolverProvider.overrideWithValue(settings),
          mcpServerRepositoryProvider.overrideWithValue(
            McpServerRepository(
              Completer<SharedPreferences>().future,
              _UnusedSecureStorage(),
              const LocalDataIdentity.guest(),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Autonomy regression'));
      run = await repository.createRun(
        query: 'test',
        title: 'test',
        conversationId: conversationId,
        metadata: {
          agentPermissionsMetadataKey: settings.defaults
              .toPermissionState()
              .toJson(),
        },
      );
      service = container.read(agentPermissionServiceProvider);
      const capability = AgentCapabilityDefinition(
        name: 'agent_mcp_call',
        description: 'MCP',
        parameters: {},
        requiredPermissionCategory: AgentPermissionCategory.mcpToolCall,
        purity: AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.cheap,
        egress: [
          AgentEgressField(
            argument: 'arguments',
            kind: AgentEgressKind.requestBody,
          ),
        ],
      );
      const arguments = <String, dynamic>{
        'server_id': 'test',
        'tool': 'change',
        'arguments': {'x': 1},
      };
      expect(
        await service.claimMcpCallApproval(
          run: run,
          capability: capability,
          arguments: arguments,
        ),
        isTrue,
      );
      settings.defaults = settings.defaults.copyWith(
        autonomy: AgentAutonomyMode.askEveryTime,
      );
      expect(
        await service.claimMcpCallApproval(
          run: run,
          capability: capability,
          arguments: arguments,
        ),
        isFalse,
      );
    },
  );

  test(
    'only an applied pending allow marks analytics as asked in this run',
    () async {
      final now = DateTime.utc(2026, 11, 15);
      final allowed = <int>[];
      final tracked = AgentPermissionService(
        repository,
        clock: () => now,
        onAllowed: allowed.add,
      );
      await repository.updatePermissionState(
        id: run.id,
        permissionState: AgentPermissionState.empty.requestConfirmation(
          category: AgentPermissionCategory.browserSubmit,
          capabilityName: 'submit',
          requestedAt: now,
        ),
      );
      final result = await tracked.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.browserSubmit,
      );
      expect(result.applied, true);
      expect(allowed, [run.id]);
      expect(
        repository.decodeMetadata(
          result.run.metadata,
        )['analyticsPermissionAllowed'],
        true,
      );
      await tracked.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.browserSubmit,
      );
      expect(allowed, [run.id]);
    },
  );

  test('overdue approval cancels the active run without granting', () async {
    final old = DateTime.utc(2020);
    await repository.updatePermissionState(
      id: run.id,
      permissionState: AgentPermissionState.empty.requestConfirmation(
        category: AgentPermissionCategory.browserSubmit,
        capabilityName: 'submit',
        requestedAt: old,
      ),
    );
    final result = await service.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.browserSubmit,
    );
    expect(result.applied, isFalse);
    expect(result.run.status, AgentRunStatus.cancelled);
    expect(
      repository.decodeMetadata(result.run.metadata)['statusReason'],
      'permission_wait_expired',
    );
  });

  test('a chat-tier wait expires and refuses a late allow', () async {
    final start = DateTime.utc(2026, 9, 20);
    final chatRun = await repository.createRun(
      query: '',
      title: 'Chat tools',
      runType: 'chat',
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty
            .requestConfirmation(
              category: AgentPermissionCategory.browserSubmit,
              capabilityName: 'submit',
              requestedAt: start,
            )
            .toJson(),
      },
    );
    // Chat-tier runs are deliberately absent from getActiveRuns(); expiry has
    // to reach them through the run id it was asked about.
    expect(
      (await repository.getActiveRuns()).map((item) => item.id),
      isNot(contains(chatRun.id)),
    );
    final late = AgentPermissionService(
      repository,
      clock: () => start.add(const Duration(hours: 25)),
    );
    final result = await late.allowOnceForRun(
      runId: chatRun.id,
      category: AgentPermissionCategory.browserSubmit,
    );
    final stored = await repository.getRun(chatRun.id);
    final metadata = repository.decodeMetadata(stored.metadata);
    expect(stored.status, AgentRunStatus.cancelled);
    expect(
      metadata[AgentRunLifecycle.statusReason],
      AgentRunLifecycle.permissionWaitExpired,
    );
    expect(result.applied, isFalse);
    expect(
      AgentPermissionState.fromRunMetadata(
        metadata,
      ).decisionFor(AgentPermissionCategory.browserSubmit),
      isNot(AgentPermissionDecision.allow),
    );
  });

  test('a chat-tier run never persists a confirmation request', () async {
    final chatRun = await repository.createRun(
      query: '',
      title: 'Chat tools',
      runType: 'chat',
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
      },
    );
    const capability = AgentCapabilityDefinition(
      name: 'agent_browser_submit_form',
      description: 'Submit a form.',
      parameters: {'type': 'object'},
      requiredPermissionCategory: AgentPermissionCategory.browserSubmit,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
    );
    await service.requestConfirmation(run: chatRun, capability: capability);
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata((await repository.getRun(chatRun.id)).metadata),
    );
    expect(permissions.pendingRequests, isEmpty);
    expect(
      permissions.decisionFor(AgentPermissionCategory.browserSubmit),
      AgentPermissionDecision.needsConfirmation,
    );
  });

  for (final seconds in [86399, 86400]) {
    test(
      'grant boundary at $seconds seconds uses persisted deadline',
      () async {
        final start = DateTime.utc(2026, 9, 20);
        final timed = AgentPermissionService(
          repository,
          clock: () => start.add(Duration(seconds: seconds)),
        );
        await repository.updatePermissionState(
          id: run.id,
          permissionState: AgentPermissionState.empty.requestConfirmation(
            category: AgentPermissionCategory.browserSubmit,
            capabilityName: 'submit',
            requestedAt: start,
          ),
        );
        final result = await timed.allowOnceForRun(
          runId: run.id,
          category: AgentPermissionCategory.browserSubmit,
        );
        expect(result.applied, seconds == 86399);
        expect(result.run.status == AgentRunStatus.cancelled, seconds == 86400);
      },
    );
  }

  test('malformed deadline cannot grant or restart the clock', () async {
    final metadata = AgentPermissionState.empty
        .requestConfirmation(
          category: AgentPermissionCategory.browserSubmit,
          capabilityName: 'submit',
          requestedAt: DateTime.utc(2026, 9, 20),
        )
        .toJson();
    (metadata['pending'] as List).single['expiresAt'] = 'broken';
    await repository.updateMetadata(
      id: run.id,
      update: (_) => {agentPermissionsMetadataKey: metadata},
    );
    final timed = AgentPermissionService(
      repository,
      clock: () => DateTime.utc(2026, 9, 20, 1),
    );
    final result = await timed.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.browserSubmit,
    );
    expect(result.applied, isFalse);
    expect(result.run.status, AgentRunStatus.cancelled);
  });

  test('simultaneous expiry and grant finish exactly once', () async {
    final now = DateTime.utc(2026, 9, 21);
    await repository.updatePermissionState(
      id: run.id,
      permissionState: AgentPermissionState.empty.requestConfirmation(
        category: AgentPermissionCategory.browserSubmit,
        capabilityName: 'submit',
        requestedAt: DateTime.utc(2026, 9, 20),
      ),
    );
    final timed = AgentPermissionService(repository, clock: () => now);
    await Future.wait<Object>([
      timed.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.browserSubmit,
      ),
      repository.expirePermissionWaitIfActive(id: run.id, clock: () => now),
      repository.expirePermissionWaitIfActive(id: run.id, clock: () => now),
    ]);
    final stored = await repository.getRun(run.id);
    expect(stored.status, AgentRunStatus.cancelled);
    expect(stored.localRevision, 1);
    expect(stored.resultMarkdown, isNull);
    expect(stored.errorMessage, isNull);
    expect(
      repository.decodeMetadata(stored.metadata).containsKey('safeMessage'),
      isFalse,
    );
  });

  const listCapability = AgentCapabilityDefinition(
    name: 'agent_workspace_list_files',
    description: 'List workspace files.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.workspaceMetadataList,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
  );
  const readCapability = AgentCapabilityDefinition(
    name: 'agent_workspace_read_file',
    description: 'Read workspace file text.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
  );
  const webSearchCapability = AgentCapabilityDefinition(
    name: 'agent_web_search',
    description: 'Search the web.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.webSearch,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
  );
  const fetchCapability = AgentCapabilityDefinition(
    name: 'agent_fetch_url',
    description: 'Fetch a public URL.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.urlFetch,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
  );
  const importWorkspaceCapability = AgentCapabilityDefinition(
    name: 'agent_connector_import_drive_file_to_workspace',
    description: 'Import a Drive file to the workspace.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.connectorContentRead,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorContentRead,
      AgentPermissionCategory.workspaceArtifactWrite,
    ],
  );
  const sendCapability = AgentCapabilityDefinition(
    name: 'agent_connector_execute_gmail_send',
    description: 'Send a Gmail draft.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
  );
  const projectWriteCapability = AgentCapabilityDefinition(
    name: 'agent_project_write_file',
    description: 'Write a file to the attached project.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
  );

  setUp(() async {
    db = createTestDatabase();
    repository = AgentRunRepository(db);
    service = AgentPermissionService(repository);
    run = await repository.createRun(
      query: 'test query',
      title: 'test run',
      metadata: {
        'researchModel': 'test-model',
        agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
      },
    );
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'autonomy refresh keeps exact payload decisions and explicit denials',
    () async {
      var settings = AgentChatSettings(
        autonomy: AgentAutonomyMode.askEveryTime,
      );
      service = AgentPermissionService(
        repository,
        currentSettings: (_) async => settings,
      );
      await repository.updatePermissionState(
        id: run.id,
        permissionState: settings.toPermissionState(),
      );
      run = await repository.getRun(run.id);
      const args = <String, dynamic>{'url': 'https://example.test/exact'};
      final exact = service.check(
        run: run,
        capability: fetchCapability,
        arguments: args,
      );
      final state = settings
          .toPermissionState()
          .grantForRun(AgentPermissionCategory.urlFetch, scope: exact.scope)
          .grantForRun(AgentPermissionCategory.webSearch)
          .denyForRun(AgentPermissionCategory.memoryWrite)
          .denyForRun(AgentPermissionCategory.urlFetch, scope: 'b' * 64)
          .requestConfirmation(
            category: AgentPermissionCategory.projectVaultWrite,
            capabilityName: projectWriteCapability.name,
            requestedAt: DateTime.now(),
          );
      await repository.updatePermissionState(
        id: run.id,
        permissionState: state,
      );
      for (final mode in [
        AgentAutonomyMode.fullyAutonomous,
        AgentAutonomyMode.askEveryTime,
      ]) {
        settings = settings.copyWith(autonomy: mode);
        run = await service.refreshForAdmission(run);
      }
      final refreshed = AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata(run.metadata),
      );
      expect(refreshed.scopedGrants, state.scopedGrants);
      expect(refreshed.scopedDenials, state.scopedDenials);
      expect(refreshed.denials, state.denials);
      expect(
        refreshed.decisionFor(AgentPermissionCategory.webSearch),
        AgentPermissionDecision.needsConfirmation,
      );
      expect(
        service
            .check(run: run, capability: fetchCapability, arguments: args)
            .isAllowed,
        isTrue,
      );
      expect(
        service
            .check(
              run: run,
              capability: fetchCapability,
              arguments: {'url': 'https://example.test/changed'},
            )
            .needsConfirmation,
        isTrue,
      );
      expect(
        service
            .check(run: run, capability: projectWriteCapability)
            .needsConfirmation,
        isTrue,
      );
      // An approval granted in the current mode must survive its next admission.
      await service.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.projectVaultWrite,
      );
      run = await service.refreshForAdmission(run);
      expect(
        service.check(run: run, capability: projectWriteCapability).isAllowed,
        isTrue,
      );
    },
  );

  test(
    'autonomy refresh retains pending requests and private metadata',
    () async {
      var settings = AgentChatSettings(
        autonomy: AgentAutonomyMode.fullyAutonomous,
      );
      service = AgentPermissionService(
        repository,
        currentSettings: (_) async => settings,
      );
      final state = settings.toPermissionState().requestConfirmation(
        category: AgentPermissionCategory.urlFetch,
        capabilityName: fetchCapability.name,
        scope: 'a' * 64,
        requestedAt: DateTime.now(),
      );
      await repository.updateMetadata(
        id: run.id,
        update: (_) => {
          agentPermissionsMetadataKey: state.toJson(),
          'unrelated': {'value': 42},
          agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
            AgentPrivateContextSource.history,
          }, sinceStepIndex: 0).toJson(),
        },
      );
      settings = settings.copyWith(autonomy: AgentAutonomyMode.askEveryTime);
      run = await service.refreshForAdmission(run);
      final metadata = repository.decodeMetadata(run.metadata);
      final next = AgentPermissionState.fromRunMetadata(metadata);
      expect(
        next.pendingRequests.single.requestKey,
        state.pendingRequests.single.requestKey,
      );
      expect(metadata['unrelated'], {'value': 42});
      expect(
        AgentPrivateContextState.fromRunMetadata(metadata).isTainted,
        isTrue,
      );
    },
  );

  test(
    'autonomy refresh cannot waive an unconfirmed critical action',
    () async {
      await repository.updatePermissionState(
        id: run.id,
        permissionState: agentPermissionStateForAutonomy(
          AgentAutonomyMode.askEveryTime,
        ),
      );
      final draft = await repository.createExternalActionDraft(
        runId: run.id,
        provider: 'drive',
        actionType: AgentExternalActionType.driveDelete,
        targetSummary: 'test',
        sanitizedPayloadSummary: 'test',
        riskLevel: AgentExternalActionRiskLevel.critical,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
        operationBindingHash: 'a' * 64,
      );
      service = AgentPermissionService(
        repository,
        currentSettings: (_) async =>
            AgentChatSettings(autonomy: AgentAutonomyMode.fullyAutonomous),
      );
      run = await service.refreshForAdmission(run);
      final decision = service.check(
        run: run,
        capability: sendCapability,
        arguments: {
          'draft_id': draft.id,
          'confirmation_token': draft.confirmationToken,
        },
      );
      expect(decision.isDenied, isTrue);
      expect(
        AgentExternalActionDraftState.fromRunMetadata(
          repository.decodeMetadata(run.metadata),
        ).draftById(draft.id)!.status,
        AgentExternalActionDraftStatus.pending,
      );
    },
  );

  for (final permissions in [
    AgentPermissionState.empty.toJson(),
    {
      ...agentPermissionStateForAutonomy(
        AgentAutonomyMode.fullyAutonomous,
      ).toJson(),
      'version': 999,
    },
    {
      ...agentPermissionStateForAutonomy(
        AgentAutonomyMode.fullyAutonomous,
      ).toJson(),
      'autonomy': 'unknown',
    },
  ]) {
    test(
      'autonomy refresh preserves legacy or malformed policy $permissions',
      () async {
        var reads = 0;
        service = AgentPermissionService(
          repository,
          currentSettings: (_) async {
            reads++;
            return AgentChatSettings(
              autonomy: AgentAutonomyMode.fullyAutonomous,
            );
          },
        );
        await repository.updateMetadata(
          id: run.id,
          update: (_) => {agentPermissionsMetadataKey: permissions},
        );
        run = await repository.getRun(run.id);
        final before = run.metadata;
        final current = await service.refreshForAdmission(run);
        expect(current.metadata, before);
        expect(reads, 0);
      },
    );
  }

  test(
    'settings read failure is logged and never restores seeded authority',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await repository.updatePermissionState(
        id: run.id,
        permissionState: agentPermissionStateForAutonomy(
          AgentAutonomyMode.fullyAutonomous,
        ),
      );
      service = AgentPermissionService(
        repository,
        currentSettings: (_) async =>
            throw const AgentChatSettingsUnavailableException(),
      );
      await expectLater(
        service.refreshForAdmission(run),
        throwsA(isA<AgentChatSettingsUnavailableException>()),
      );
      expect(lines.join(), contains('event=agent.chat_settings_load.degraded'));
      expect(
        lines.join(),
        contains('errorCode=agent_chat_settings_unavailable'),
      );
    },
  );

  test('account switch during settings resolution fences admission', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await repository.updatePermissionState(
      id: run.id,
      permissionState: agentPermissionStateForAutonomy(
        AgentAutonomyMode.fullyAutonomous,
      ),
    );
    final before = (await repository.getRun(run.id)).metadata;
    final started = Completer<void>();
    final read = Completer<AgentChatSettings>();
    var current = true;
    service = AgentPermissionService(
      repository,
      currentSettings: (_) {
        started.complete();
        return read.future;
      },
      requireCurrent: () {
        if (!current) throw const LocalDataWorkAdmissionException();
      },
    );
    final admission = service.refreshForAdmission(run);
    final refused = expectLater(
      admission,
      throwsA(isA<LocalDataWorkAdmissionException>()),
    );
    await started.future;
    current = false;
    read.complete(AgentChatSettings(autonomy: AgentAutonomyMode.askEveryTime));
    await refused;
    expect((await repository.getRun(run.id)).metadata, before);
    expect(lines.join(), contains('event=agent.chat_settings_load.degraded'));
  });

  test(
    'stalled settings read times out without publishing a late result',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await repository.updatePermissionState(
        id: run.id,
        permissionState: agentPermissionStateForAutonomy(
          AgentAutonomyMode.fullyAutonomous,
        ),
      );
      final read = Completer<AgentChatSettings>();
      service = AgentPermissionService(
        repository,
        currentSettings: (_) => read.future,
      );
      await expectLater(
        service.refreshForAdmission(run),
        throwsA(isA<TimeoutException>()),
      );
      expect(
        lines.join(),
        contains('event=performance.bounded_operation.timed_out'),
      );
      read.complete(
        AgentChatSettings(autonomy: AgentAutonomyMode.askEveryTime),
      );
      await Future<void>.delayed(Duration.zero);
      final persisted = AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata((await repository.getRun(run.id)).metadata),
      );
      expect(persisted.autonomy, AgentAutonomyMode.fullyAutonomous);
    },
  );

  test('page-read grant stays in its run and cannot grant effects', () async {
    await repository.updatePermissionState(
      id: run.id,
      permissionState: agentPermissionStateForAutonomy(
        AgentAutonomyMode.semiAutonomous,
      ),
    );
    run = await repository.getRun(run.id);
    final first = service.check(
      run: run,
      capability: fetchCapability,
      arguments: {'url': 'https://first.example/a'},
    );
    expect(first.needsConfirmation, true);
    await service.requestConfirmation(
      run: run,
      capability: fetchCapability,
      category: first.category,
      scope: first.scope,
    );
    final granted = await service.allowOnceForRun(
      runId: run.id,
      category: first.category,
      scope: first.scope,
    );
    expect(granted.applied, true);
    run = granted.run;
    for (final url in ['https://second.example/b', 'https://third.example/c']) {
      expect(
        service
            .check(
              run: run,
              capability: fetchCapability,
              arguments: {'url': url},
            )
            .isAllowed,
        true,
      );
    }
    // Use the shipped definitions so browser purity and category changes
    // cannot silently expand this exception.
    for (final name in [
      'agent_browser_open',
      'agent_browser_navigate',
      'agent_browser_tabs',
    ]) {
      final capability = AgentBrowserV2Capability(
        name,
        _Browser(),
        repository,
        service,
      ).definition;
      expect(
        service
            .check(
              run: run,
              capability: capability,
              arguments: {
                'url': 'https://browser.example/page',
                if (name == 'agent_browser_tabs') 'action': 'open',
              },
            )
            .isAllowed,
        true,
      );
    }
    for (final (name, category, kind) in [
      ('post', AgentPermissionCategory.urlFetch, AgentEgressKind.requestBody),
      (
        'submit',
        AgentPermissionCategory.browserSubmit,
        AgentEgressKind.browserInput,
      ),
      ('upload', AgentPermissionCategory.browserSubmit, AgentEgressKind.upload),
      (
        'agent_mcp_call',
        AgentPermissionCategory.mcpToolCall,
        AgentEgressKind.requestBody,
      ),
    ]) {
      final capability = AgentCapabilityDefinition(
        name: name,
        description: 'Effect',
        parameters: {},
        requiredPermissionCategory: category,
        purity: AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.cheap,
        egress: [AgentEgressField(argument: 'body', kind: kind)],
      );
      expect(
        service
            .check(
              run: run,
              capability: capability,
              arguments: {'url': 'https://effect.example/', 'body': 'value'},
              resolvedContent: {
                'body': const AgentResolvedEgressContent(
                  name: 'upload',
                  bytes: [1, 2],
                ),
              },
            )
            .needsConfirmation,
        true,
        reason: name,
      );
    }
    // Existing category rules may already allow typing and ordinary writes.
    // A page grant must not override a separately configured ask-first rule.
    final current = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(run.metadata),
    );
    await repository.updatePermissionState(
      id: run.id,
      permissionState: AgentPermissionState(
        autonomy: current.autonomy,
        grants: current.grants.difference({
          AgentPermissionCategory.browserInteract,
          AgentPermissionCategory.projectVaultWrite,
        }),
        askFirst: {
          AgentPermissionCategory.browserInteract,
          AgentPermissionCategory.projectVaultWrite,
        },
        scopedGrants: current.scopedGrants,
      ),
    );
    run = await repository.getRun(run.id);
    expect(
      service
          .check(run: run, capability: projectWriteCapability)
          .needsConfirmation,
      true,
    );
    final typing = AgentBrowserV2Capability(
      'agent_browser_type',
      _Browser(),
      repository,
      service,
    ).definition;
    expect(
      service
          .check(run: run, capability: typing, arguments: {'text': 'hello'})
          .needsConfirmation,
      true,
    );
    final other = AgentPermissionService(repository, accountScope: 'other');
    expect(
      other
          .check(
            run: run,
            capability: fetchCapability,
            arguments: {'url': 'https://second.example/b'},
          )
          .needsConfirmation,
      true,
    );
    final restarted = await repository.createRun(
      query: '',
      title: 'Restart',
      metadata: repository.decodeMetadata(run.metadata),
    );
    expect(
      service
          .check(
            run: restarted,
            capability: fetchCapability,
            arguments: {'url': 'https://second.example/b'},
          )
          .needsConfirmation,
      true,
    );
  });

  test(
    'Stop ends the page-read task grant and rejects late approval',
    () async {
      await repository.updatePermissionState(
        id: run.id,
        permissionState: agentPermissionStateForAutonomy(
          AgentAutonomyMode.semiAutonomous,
        ),
      );
      run = await repository.getRun(run.id);
      final request = service.check(
        run: run,
        capability: fetchCapability,
        arguments: {'url': 'https://start.example/'},
      );
      await service.requestConfirmation(
        run: run,
        capability: fetchCapability,
        category: request.category,
        scope: request.scope,
      );
      final allowed = await service.allowOnceForRun(
        runId: run.id,
        category: request.category,
        scope: request.scope,
      );
      expect(allowed.applied, true);
      await repository.markRunTerminalIfActive(
        id: run.id,
        status: AgentRunStatus.cancelled,
      );
      final stopped = await repository.getRun(run.id);
      expect(
        service
            .check(
              run: stopped,
              capability: fetchCapability,
              arguments: {'url': 'https://after-stop.example/'},
            )
            .isAllowed,
        false,
      );
      expect(
        (await service.allowOnceForRun(
          runId: run.id,
          category: request.category,
          scope: request.scope,
        )).applied,
        false,
      );
    },
  );

  for (final name in ['agent_browser_open_page', 'future_public_url_tool']) {
    test('$name requires first-contact host approval', () {
      final capability = AgentCapabilityDefinition(
        name: name,
        description: 'Open a public page.',
        parameters: const {'type': 'object'},
        requiredPermissionCategory: AgentPermissionCategory.browserInspect,
        requiredPermissionCategories: const [
          AgentPermissionCategory.browserInspect,
          AgentPermissionCategory.urlFetch,
        ],
        purity: AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.expensive,
      );
      final result = service.check(
        run: run,
        capability: capability,
        arguments: const {'url': 'https://Untrusted.Example./page'},
      );
      expect(result.decision, AgentPermissionDecision.needsConfirmation);
      expect(result.category, AgentPermissionCategory.urlFetch);
      expect(result.scope, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(
        service
            .check(
              run: run,
              capability: capability,
              arguments: const {'url': 'https://untrusted.example/page'},
              trustedUrlFetchHosts: const {'untrusted.example'},
            )
            .decision,
        AgentPermissionDecision.allow,
      );
    });
  }

  test('auto-allows workspace metadata listing by default', () {
    final result = service.check(run: run, capability: listCapability);

    expect(result.decision, AgentPermissionDecision.allow);
  });

  test('auto-allows web search by default', () {
    final result = service.check(run: run, capability: webSearchCapability);

    expect(result.decision, AgentPermissionDecision.allow);
  });

  test('auto-allows a URL host explicitly present in the user request', () {
    final result = service.check(
      run: run,
      capability: fetchCapability,
      arguments: const {'url': 'https://docs.example.com/article'},
      trustedUrlFetchHosts: const {'docs.example.com'},
    );

    expect(result.decision, AgentPermissionDecision.allow);
    expect(result.scope, null);
  });

  test('requires payload-scoped confirmation for a first-contact URL', () {
    final result = service.check(
      run: run,
      capability: fetchCapability,
      arguments: const {'url': 'https://recipe.example/secret'},
    );

    expect(result.decision, AgentPermissionDecision.needsConfirmation);
    expect(result.category, AgentPermissionCategory.urlFetch);
    expect(result.scope, matches(RegExp(r'^[0-9a-f]{64}$')));
  });

  test('a scoped URL allow covers only that exact URL and payload', () async {
    var result = service.check(
      run: run,
      capability: fetchCapability,
      arguments: const {'url': 'https://recipe.example/first'},
    );
    final approvalScope = result.scope;
    await service.requestConfirmation(
      run: run,
      capability: fetchCapability,
      category: result.category,
      scope: result.scope,
    );
    await service.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.urlFetch,
      scope: result.scope,
    );
    final updated = await repository.getRun(run.id);

    final same = service.check(
      run: updated,
      capability: fetchCapability,
      arguments: const {'url': 'https://recipe.example/first'},
    );
    result = service.check(
      run: updated,
      capability: fetchCapability,
      arguments: const {'url': 'https://recipe.example/second'},
    );
    final otherHost = service.check(
      run: updated,
      capability: fetchCapability,
      arguments: const {'url': 'https://other.example/'},
    );
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(updated.metadata),
    );

    expect(same.decision, AgentPermissionDecision.allow);
    expect(
      AgentPermissionService(repository, accountScope: 'other-account')
          .check(
            run: updated,
            capability: fetchCapability,
            arguments: const {'url': 'https://recipe.example/first'},
          )
          .decision,
      AgentPermissionDecision.needsConfirmation,
    );
    expect(result.decision, AgentPermissionDecision.needsConfirmation);
    expect(otherHost.decision, AgentPermissionDecision.needsConfirmation);
    expect(permissions.scopedGrants, contains('url_fetch:$approvalScope'));
    expect(
      permissions.grants,
      isNot(contains(AgentPermissionCategory.urlFetch)),
    );
  });

  test('a scoped decision is bound to the displayed pending host', () async {
    final result = service.check(
      run: run,
      capability: fetchCapability,
      arguments: const {'url': 'https://shown.example/article'},
    );
    await service.requestConfirmation(
      run: run,
      capability: fetchCapability,
      category: result.category,
      scope: result.scope,
    );

    final update = await service.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.urlFetch,
      scope: 'changed.example',
    );
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(update.run.metadata),
    );

    expect(update.applied, isFalse);
    expect(update.status, AgentPermissionUpdateStatus.ignoredNoPendingRequest);
    expect(permissions.pendingRequests.single.scope, result.scope);
    expect(permissions.scopedGrants, isEmpty);
  });

  test('a scoped URL denial does not deny a different host', () async {
    final first = service.check(
      run: run,
      capability: fetchCapability,
      arguments: const {'url': 'https://blocked.example/'},
    );
    await service.requestConfirmation(
      run: run,
      capability: fetchCapability,
      category: first.category,
      scope: first.scope,
    );
    await service.denyForRun(
      runId: run.id,
      category: AgentPermissionCategory.urlFetch,
      scope: first.scope,
    );
    final updated = await repository.getRun(run.id);

    final denied = service.check(
      run: updated,
      capability: fetchCapability,
      arguments: const {'url': 'https://blocked.example/'},
    );
    final otherHost = service.check(
      run: updated,
      capability: fetchCapability,
      arguments: const {'url': 'https://other.example/'},
    );

    expect(denied.decision, AgentPermissionDecision.deny);
    expect(otherHost.decision, AgentPermissionDecision.needsConfirmation);
  });

  test(
    'a changed query and page-injected request need fresh approval',
    () async {
      final first = service.check(
        run: run,
        capability: fetchCapability,
        arguments: const {'url': 'https://trusted.example/read?q=one'},
        trustedUrlFetchHosts: const {'trusted.example'},
      );
      expect(first.decision, AgentPermissionDecision.allow);

      await repository.updateRun(
        id: run.id,
        metadata: {
          agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
          agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
            AgentPrivateContextSource.history,
          }, sinceStepIndex: 0).toJson(),
        },
      );
      final tainted = await repository.getRun(run.id);
      final approved = service.check(
        run: tainted,
        capability: fetchCapability,
        arguments: const {'url': 'https://trusted.example/read?q=one'},
        trustedUrlFetchHosts: const {'trusted.example'},
      );
      expect(approved.decision, AgentPermissionDecision.needsConfirmation);
      await service.requestConfirmation(
        run: tainted,
        capability: fetchCapability,
        category: approved.category,
        scope: approved.scope,
      );
      await service.allowOnceForRun(
        runId: run.id,
        category: approved.category,
        scope: approved.scope,
      );
      final updated = await repository.getRun(run.id);
      expect(
        service
            .check(
              run: updated,
              capability: fetchCapability,
              arguments: const {'url': 'https://trusted.example/read?q=one'},
              trustedUrlFetchHosts: const {'trusted.example'},
            )
            .decision,
        AgentPermissionDecision.allow,
      );
      for (final url in [
        'https://trusted.example/read?q=two',
        'https://trusted.example/send?private=page-injected',
      ]) {
        expect(
          service
              .check(
                run: updated,
                capability: fetchCapability,
                arguments: {'url': url},
                trustedUrlFetchHosts: const {'trusted.example'},
              )
              .decision,
          AgentPermissionDecision.needsConfirmation,
        );
      }
    },
  );

  test('changing a request body or form value needs fresh approval', () async {
    const request = AgentCapabilityDefinition(
      name: 'post_form',
      description: 'Submit form data.',
      parameters: {'type': 'object'},
      egress: [
        AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
        AgentEgressField(argument: 'body', kind: AgentEgressKind.requestBody),
        AgentEgressField(
          argument: 'fields.value',
          kind: AgentEgressKind.browserInput,
        ),
      ],
      requiredPermissionCategory: AgentPermissionCategory.browserSubmit,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
    );
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
        agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
          AgentPrivateContextSource.memory,
        }, sinceStepIndex: 0).toJson(),
      },
    );
    final tainted = await repository.getRun(run.id);
    final arguments = {
      'url': 'https://example.test/form',
      'body': 'private=one',
      'fields': [
        {'value': 'first'},
      ],
    };
    final first = service.check(
      run: tainted,
      capability: request,
      arguments: arguments,
    );
    await service.requestConfirmation(
      run: tainted,
      capability: request,
      category: first.category,
      scope: first.scope,
    );
    final pending = await repository.getRun(run.id);
    final preview =
        repository.decodeMetadata(
              pending.metadata,
            )[AgentPermissionService.egressPreviewMetadataKey]
            as Map;
    expect(preview['destination'], arguments['url']);
    expect(preview['action'], request.name);
    expect(preview['payload'], contains('private=one'));
    expect(preview['payload'], contains('first'));
    await service.allowOnceForRun(
      runId: run.id,
      category: first.category,
      scope: first.scope,
    );
    final approved = await repository.getRun(run.id);
    expect(
      repository.decodeMetadata(approved.metadata),
      isNot(contains(AgentPermissionService.egressPreviewMetadataKey)),
    );
    expect(
      service
          .check(run: approved, capability: request, arguments: arguments)
          .decision,
      AgentPermissionDecision.allow,
    );
    for (final changed in [
      {...arguments, 'body': 'private=two'},
      {
        ...arguments,
        'fields': [
          {'value': 'second'},
        ],
      },
    ]) {
      expect(
        service
            .check(run: approved, capability: request, arguments: changed)
            .decision,
        AgentPermissionDecision.needsConfirmation,
      );
    }
  });

  test(
    'large previews show a byte count and still bind the hidden suffix',
    () async {
      const request = AgentCapabilityDefinition(
        name: 'post_body',
        description: 'Send data.',
        parameters: {'type': 'object'},
        egress: [
          AgentEgressField(argument: 'body', kind: AgentEgressKind.requestBody),
        ],
        requiredPermissionCategory:
            AgentPermissionCategory.connectorExternalWrite,
        purity: AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.expensive,
      );
      await repository.updateRun(
        id: run.id,
        metadata: {
          agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
          agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
            AgentPrivateContextSource.history,
          }, sinceStepIndex: 0).toJson(),
        },
      );
      final tainted = await repository.getRun(run.id);
      final prefix = List.filled(3000, 'a').join();
      final firstBody = '${prefix}first';
      final first = service.check(
        run: tainted,
        capability: request,
        arguments: {'body': firstBody},
      );
      await service.requestConfirmation(
        run: tainted,
        capability: request,
        category: first.category,
        scope: first.scope,
      );
      final pending = await repository.getRun(run.id);
      final preview =
          repository.decodeMetadata(
                pending.metadata,
              )[AgentPermissionService.egressPreviewMetadataKey]
              as Map;
      expect(preview['truncated'], isTrue);
      expect(preview['bytes'], greaterThan(3000));
      expect((preview['payload'] as String).length, lessThan(3000));
      // A truncated preview (with its full byte count) can be approved; the
      // approval still binds to the digest of the whole payload.
      final granted = await service.allowOnceForRun(
        runId: run.id,
        category: first.category,
        scope: first.scope,
      );
      expect(granted.applied, isTrue);
      final approved = await repository.getRun(run.id);
      expect(
        service
            .check(
              run: approved,
              capability: request,
              arguments: {'body': firstBody},
            )
            .decision,
        AgentPermissionDecision.allow,
      );
      expect(
        service
            .check(
              run: approved,
              capability: request,
              arguments: {'body': '${prefix}second'},
            )
            .decision,
        AgentPermissionDecision.needsConfirmation,
      );
    },
  );

  test('a missing exact preview cannot be approved', () async {
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
        agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
          AgentPrivateContextSource.history,
        }, sinceStepIndex: 0).toJson(),
      },
    );
    final tainted = await repository.getRun(run.id);
    final check = service.check(
      run: tainted,
      capability: fetchCapability,
      arguments: const {'url': 'https://example.test/private'},
    );
    await service.requestConfirmation(
      run: tainted,
      capability: fetchCapability,
      category: check.category,
      scope: check.scope,
    );
    final pending = await repository.getRun(run.id);
    final metadata = repository.decodeMetadata(pending.metadata)
      ..remove(AgentPermissionService.egressPreviewMetadataKey);
    await repository.updateRun(id: run.id, metadata: metadata);
    final result = await service.allowOnceForRun(
      runId: run.id,
      category: check.category,
      scope: check.scope,
    );
    expect(result.applied, isFalse);
    expect(result.status, AgentPermissionUpdateStatus.ignoredNoPendingRequest);
  });

  test('a child never inherits an upload approval', () async {
    const upload = AgentCapabilityDefinition(
      name: 'upload',
      description: 'Upload an artifact.',
      parameters: {'type': 'object'},
      egress: [
        AgentEgressField(argument: 'file', kind: AgentEgressKind.upload),
      ],
      requiredPermissionCategory:
          AgentPermissionCategory.connectorExternalWrite,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
    );
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
        agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
          AgentPrivateContextSource.history,
        }, sinceStepIndex: 0).toJson(),
      },
    );
    final tainted = await repository.getRun(run.id);
    const firstUpload = AgentResolvedEgressContent(
      name: 'notes.txt',
      bytes: [1, 2, 3],
    );
    final first = service.check(
      run: tainted,
      capability: upload,
      arguments: const {'file': 'file-1'},
      resolvedContent: const {'file': firstUpload},
    );
    expect(first.decision, AgentPermissionDecision.needsConfirmation);
    await service.requestConfirmation(
      run: tainted,
      capability: upload,
      category: first.category,
      scope: first.scope,
    );
    final pending = await repository.getRun(run.id);
    final preview =
        repository.decodeMetadata(
              pending.metadata,
            )[AgentPermissionService.egressPreviewMetadataKey]
            as Map;
    expect(preview['payload'], contains('notes.txt'));
    expect(preview['payload'], contains('"bytes":3'));
    await service.allowOnceForRun(
      runId: run.id,
      category: first.category,
      scope: first.scope,
    );
    final approved = await repository.getRun(run.id);
    expect(
      service
          .check(
            run: approved,
            capability: upload,
            arguments: const {'file': 'file-1'},
            resolvedContent: const {'file': firstUpload},
          )
          .decision,
      AgentPermissionDecision.allow,
    );
    expect(
      service
          .check(
            run: approved,
            capability: upload,
            arguments: const {'file': 'file-1'},
            resolvedContent: const {
              'file': AgentResolvedEgressContent(
                name: 'notes.txt',
                bytes: [1, 2, 4],
              ),
            },
          )
          .decision,
      AgentPermissionDecision.needsConfirmation,
    );
    expect(
      service
          .check(
            run: approved,
            capability: upload,
            arguments: const {'file': 'file-1'},
          )
          .decision,
      AgentPermissionDecision.deny,
    );
    final child = await repository.createRun(
      query: '',
      title: 'Child',
      parentRunId: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.fromRunMetadata(
          repository.decodeMetadata(approved.metadata),
        ).toJson(),
      },
    );
    final childCheck = service.check(
      run: child,
      capability: upload,
      arguments: const {'file': 'file-1'},
      resolvedContent: const {'file': firstUpload},
    );
    expect(childCheck.decision, AgentPermissionDecision.needsConfirmation);
    expect(childCheck.scope, matches(RegExp(r'^[0-9a-f]{64}$')));
  });

  test('browser preview shows hidden data but masks password values', () async {
    const submit = AgentCapabilityDefinition(
      name: 'agent_browser_execute_submit_draft',
      description: 'Submit a form.',
      parameters: {'type': 'object'},
      egress: [
        AgentEgressField(
          argument: 'browser_draft_id',
          kind: AgentEgressKind.browserInput,
        ),
      ],
      requiredPermissionCategory: AgentPermissionCategory.browserSubmit,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
    );
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
        agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
          AgentPrivateContextSource.history,
        }, sinceStepIndex: 0).toJson(),
      },
    );
    final tainted = await repository.getRun(run.id);
    final content = AgentResolvedEgressContent(
      name: 'https://example.com/received',
      bytes: utf8.encode(
        jsonEncode({
          'url': 'https://example.com/received',
          'method': 'post',
          'fields': [
            {'name': 'csrf', 'value': 'csrf-test-123', 'masked': false},
            {'name': 'password', 'value': 'private-test-456', 'masked': true},
          ],
        }),
      ),
    );
    final check = service.check(
      run: tainted,
      capability: submit,
      arguments: const {'browser_draft_id': 'draft-1'},
      resolvedContent: {'browser_draft_id': content},
    );
    await service.requestConfirmation(
      run: tainted,
      capability: submit,
      category: check.category,
      scope: check.scope,
    );
    final pending = await repository.getRun(run.id);
    final preview =
        repository.decodeMetadata(
              pending.metadata,
            )[AgentPermissionService.egressPreviewMetadataKey]
            as Map;
    expect(preview['destination'], 'https://example.com/received');
    expect(preview['payload'], contains('csrf-test-123'));
    expect(preview['payload'], contains('"csrf" → "csrf-test-123"'));
    expect(preview['payload'], isNot(contains('private-test-456')));
    expect(preview['payload'], contains('••••'));
  });

  test('pending egress preview is cleared when a run ends', () async {
    const capability = AgentCapabilityDefinition(
      name: 'agent_test_upload',
      description: 'Upload one file.',
      parameters: {'type': 'object'},
      egress: [
        AgentEgressField(argument: 'file', kind: AgentEgressKind.upload),
      ],
      requiredPermissionCategory:
          AgentPermissionCategory.connectorExternalWrite,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
    );
    Future<AgentRun> requestPreview(AgentRun target) async {
      await repository.updateRun(
        id: target.id,
        metadata: {
          agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
            AgentPrivateContextSource.history,
          }, sinceStepIndex: 0).toJson(),
        },
      );
      final current = await repository.getRun(target.id);
      final check = service.check(
        run: current,
        capability: capability,
        arguments: const {'file': 'file-1'},
        resolvedContent: const {
          'file': AgentResolvedEgressContent(
            name: 'note.txt',
            bytes: [1, 2, 3],
          ),
        },
      );
      final pending = await service.requestConfirmation(
        run: current,
        capability: capability,
        category: check.category,
        scope: check.scope,
      );
      expect(
        repository.decodeMetadata(pending.metadata),
        contains(AgentPermissionService.egressPreviewMetadataKey),
      );
      return pending;
    }

    final first = await requestPreview(run);
    await repository.markRunTerminalIfActive(
      id: first.id,
      status: AgentRunStatus.cancelled,
    );
    expect(
      repository.decodeMetadata((await repository.getRun(first.id)).metadata),
      isNot(contains(AgentPermissionService.egressPreviewMetadataKey)),
    );

    final second = await repository.createRun(query: '', title: 'Second');
    await requestPreview(second);
    await repository.updateRun(id: second.id, status: AgentRunStatus.completed);
    expect(
      repository.decodeMetadata((await repository.getRun(second.id)).metadata),
      isNot(contains(AgentPermissionService.egressPreviewMetadataKey)),
    );
  });

  test('delegation asks again for changed child instructions', () async {
    const delegation = AgentCapabilityDefinition(
      name: 'delegate_task',
      description: 'Start a child task.',
      parameters: {'type': 'object'},
      egress: [
        AgentEgressField(argument: 'task', kind: AgentEgressKind.delegatedTask),
        AgentEgressField(
          argument: 'expectedOutput',
          kind: AgentEgressKind.delegatedTask,
        ),
      ],
      requiredPermissionCategory: AgentPermissionCategory.workspaceMetadataList,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
    );
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
        agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
          AgentPrivateContextSource.history,
        }, sinceStepIndex: 0).toJson(),
      },
    );
    final tainted = await repository.getRun(run.id);
    final first = service.check(
      run: tainted,
      capability: delegation,
      arguments: const {'task': 'Summarize one', 'expectedOutput': 'Short'},
    );
    expect(first.decision, AgentPermissionDecision.needsConfirmation);
    await service.requestConfirmation(
      run: tainted,
      capability: delegation,
      category: first.category,
      scope: first.scope,
    );
    await service.allowOnceForRun(
      runId: run.id,
      category: first.category,
      scope: first.scope,
    );
    final approved = await repository.getRun(run.id);
    expect(
      service
          .check(
            run: approved,
            capability: delegation,
            arguments: const {
              'task': 'Summarize one',
              'expectedOutput': 'Short',
            },
          )
          .decision,
      AgentPermissionDecision.allow,
    );
    expect(
      service
          .check(
            run: approved,
            capability: delegation,
            arguments: const {
              'task': 'Summarize two',
              'expectedOutput': 'Short',
            },
          )
          .decision,
      AgentPermissionDecision.needsConfirmation,
    );
  });

  test('auto-allows workspace content reads by default', () {
    final result = service.check(run: run, capability: readCapability);

    expect(result.decision, AgentPermissionDecision.allow);
  });

  test('requires confirmation for connector external writes by default', () {
    final result = service.check(run: run, capability: sendCapability);

    expect(result.decision, AgentPermissionDecision.needsConfirmation);
  });

  test('multi-category capability blocks on each missing category', () async {
    // Both categories auto-allow by default, so pin them to ask-first via
    // run metadata to exercise the per-category blocking order.
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentChatSettings(
          permissionModes: {
            AgentPermissionCategory.connectorContentRead:
                AgentPermissionMode.askFirst,
            AgentPermissionCategory.workspaceArtifactWrite:
                AgentPermissionMode.askFirst,
          },
        ).toPermissionState().toJson(),
      },
    );
    run = await repository.getRun(run.id);
    var result = service.check(run: run, capability: importWorkspaceCapability);

    expect(result.decision, AgentPermissionDecision.needsConfirmation);
    expect(result.category, AgentPermissionCategory.connectorContentRead);

    await service.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.connectorContentRead,
    );
    final connectorAllowed = await repository.getRun(run.id);
    result = service.check(
      run: connectorAllowed,
      capability: importWorkspaceCapability,
    );

    expect(result.decision, AgentPermissionDecision.needsConfirmation);
    expect(result.category, AgentPermissionCategory.workspaceArtifactWrite);

    await service.denyForRun(
      runId: run.id,
      category: AgentPermissionCategory.workspaceArtifactWrite,
    );
    final writeDenied = await repository.getRun(run.id);
    result = service.check(
      run: writeDenied,
      capability: importWorkspaceCapability,
    );

    expect(result.decision, AgentPermissionDecision.deny);
    expect(result.category, AgentPermissionCategory.workspaceArtifactWrite);
  });

  test('new agent chat defaults seed semi-autonomous grants', () async {
    final defaults = AgentChatSettings.defaults();
    final state = defaults.toPermissionState();

    expect(defaults.autonomy, AgentAutonomyMode.semiAutonomous);
    for (final category in AgentPermissionCategory.values) {
      expect(defaults.modeFor(category), AgentPermissionMode.automatic);
      expect(state.decisionFor(category), AgentPermissionDecision.allow);
    }

    await repository.updateRun(
      id: run.id,
      metadata: {agentPermissionsMetadataKey: state.toJson()},
    );
    final updated = await repository.getRun(run.id);

    final result = service.check(run: updated, capability: readCapability);

    expect(result.decision, AgentPermissionDecision.allow);
  });

  test('empty permission state falls back to category defaults', () {
    for (final category in _defaultAskFirstCategories) {
      expect(
        AgentPermissionState.empty.decisionFor(category),
        AgentPermissionDecision.needsConfirmation,
        reason: category.jsonName,
      );
    }
    for (final category in _defaultAutomaticCategories) {
      expect(
        AgentPermissionState.empty.decisionFor(category),
        AgentPermissionDecision.allow,
        reason: category.jsonName,
      );
    }
  });

  test('valid legacy v1 metadata retains historical decisions', () {
    final state = AgentPermissionState.fromRunMetadata({
      agentPermissionsMetadataKey: {
        'version': 1,
        'grants': [AgentPermissionCategory.workspaceContentRead.jsonName],
        'denials': [AgentPermissionCategory.projectVaultWrite.jsonName],
      },
    });

    expect(
      state.decisionFor(AgentPermissionCategory.workspaceContentRead),
      AgentPermissionDecision.allow,
    );
    expect(
      state.decisionFor(AgentPermissionCategory.projectVaultWrite),
      AgentPermissionDecision.deny,
    );
  });

  test('legacy v1 decisions for newer categories fail closed', () {
    final state = AgentPermissionState.fromRunMetadata({
      agentPermissionsMetadataKey: {
        'version': 1,
        'grants': [
          AgentPermissionCategory.workspaceContentRead.jsonName,
          AgentPermissionCategory.memoryRead.jsonName,
        ],
      },
    });

    expect(
      state.decisionFor(AgentPermissionCategory.workspaceContentRead),
      AgentPermissionDecision.needsConfirmation,
    );
    for (final category in _newSensitivePermissionCategories) {
      expect(
        state.decisionFor(category),
        AgentPermissionDecision.needsConfirmation,
        reason: 'malformed legacy blob must not decide ${category.jsonName}',
      );
    }
  });

  test('version 2 metadata retains its category decisions after upgrade', () {
    final state = AgentPermissionState.fromRunMetadata({
      agentPermissionsMetadataKey: {
        'version': 2,
        'grants': [AgentPermissionCategory.memoryRead.jsonName],
        'denials': [AgentPermissionCategory.workspaceContentRead.jsonName],
        'askFirst': [AgentPermissionCategory.webSearch.jsonName],
      },
    });

    expect(
      state.decisionFor(AgentPermissionCategory.memoryRead),
      AgentPermissionDecision.allow,
    );
    expect(
      state.decisionFor(AgentPermissionCategory.workspaceContentRead),
      AgentPermissionDecision.deny,
    );
    expect(
      state.decisionFor(AgentPermissionCategory.webSearch),
      AgentPermissionDecision.needsConfirmation,
    );
  });

  test('malformed scoped grants fail closed', () {
    final state = AgentPermissionState.fromRunMetadata({
      agentPermissionsMetadataKey: {
        'version': 3,
        'scopedGrants': [
          'url_fetch:allowed.example',
          'url_fetch:blocked.example/path',
          'unknown_category:allowed.example',
        ],
      },
    });

    expect(
      state.decisionForScope(
        AgentPermissionCategory.urlFetch,
        'allowed.example',
      ),
      AgentPermissionDecision.needsConfirmation,
    );
    expect(
      state.decisionForScope(
        AgentPermissionCategory.urlFetch,
        'blocked.example',
      ),
      AgentPermissionDecision.needsConfirmation,
    );
  });

  test('ask-first agent chat setting requests confirmation', () async {
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentChatSettings(
          permissionModes: {
            AgentPermissionCategory.webSearch: AgentPermissionMode.askFirst,
          },
        ).toPermissionState().toJson(),
      },
    );
    final updated = await repository.getRun(run.id);

    final result = service.check(run: updated, capability: webSearchCapability);

    expect(result.decision, AgentPermissionDecision.needsConfirmation);
  });

  test('attached project write still honors ask-first', () async {
    await repository.updateRun(
      id: run.id,
      metadata: {
        'attachedProjectId': 42,
        agentPermissionsMetadataKey: const AgentPermissionState(
          askFirst: {AgentPermissionCategory.projectVaultWrite},
        ).toJson(),
      },
    );
    final updated = await repository.getRun(run.id);

    final result = service.check(
      run: updated,
      capability: projectWriteCapability,
    );

    expect(result.decision, AgentPermissionDecision.needsConfirmation);
    expect(result.category, AgentPermissionCategory.projectVaultWrite);
  });

  test('persists an explicit per-run allow without losing metadata', () async {
    final update = await service.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.connectorExternalWrite,
    );

    final updated = await repository.getRun(run.id);
    final result = service.check(run: updated, capability: sendCapability);
    final metadata = repository.decodeMetadata(updated.metadata);
    final permissions = AgentPermissionState.fromRunMetadata(metadata);

    expect(update.applied, isTrue);
    expect(update.status, AgentPermissionUpdateStatus.applied);
    expect(result.decision, AgentPermissionDecision.allow);
    expect(metadata['researchModel'], 'test-model');
    expect(
      permissions.grants,
      contains(AgentPermissionCategory.connectorExternalWrite),
    );
  });

  test('persists an explicit per-run denial', () async {
    final update = await service.denyForRun(
      runId: run.id,
      category: AgentPermissionCategory.connectorExternalWrite,
    );

    final updated = await repository.getRun(run.id);
    final result = service.check(run: updated, capability: sendCapability);
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(updated.metadata),
    );

    expect(update.applied, isTrue);
    expect(update.status, AgentPermissionUpdateStatus.applied);
    expect(result.decision, AgentPermissionDecision.deny);
    expect(
      permissions.denials,
      contains(AgentPermissionCategory.connectorExternalWrite),
    );
  });

  test('active pending allow applies and clears pending request', () async {
    await service.requestConfirmation(run: run, capability: sendCapability);

    final update = await service.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.connectorExternalWrite,
    );
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(update.run.metadata),
    );

    expect(update.applied, isTrue);
    expect(update.status, AgentPermissionUpdateStatus.applied);
    expect(
      permissions.grants,
      contains(AgentPermissionCategory.connectorExternalWrite),
    );
    expect(permissions.pendingRequests, isEmpty);
  });

  test('stale v1 permission decisions fail closed', () async {
    await repository.updateRun(
      id: run.id,
      metadata: {
        'researchModel': 'test-model',
        agentPermissionsMetadataKey: {
          'version': 1,
          'denials': [AgentPermissionCategory.webSearch.jsonName],
          'pending': [
            {
              'category': AgentPermissionCategory.webSearch.jsonName,
              'capability': webSearchCapability.name,
              'requestedAt': DateTime(2026, 6, 8, 12).toUtc().toIso8601String(),
            },
          ],
        },
      },
    );

    final updated = await repository.getRun(run.id);
    final result = service.check(run: updated, capability: webSearchCapability);
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(updated.metadata),
    );

    expect(result.decision, AgentPermissionDecision.needsConfirmation);
    expect(permissions.denials, isEmpty);
    expect(permissions.pendingRequests, isEmpty);
  });

  test('allow after denial is ignored and preserves denial', () async {
    await service.requestConfirmation(run: run, capability: sendCapability);
    await service.denyForRun(
      runId: run.id,
      category: AgentPermissionCategory.connectorExternalWrite,
    );

    final update = await service.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.connectorExternalWrite,
    );
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(update.run.metadata),
    );

    expect(update.applied, isFalse);
    expect(update.status, AgentPermissionUpdateStatus.ignoredPreviouslyDenied);
    expect(
      permissions.denials,
      contains(AgentPermissionCategory.connectorExternalWrite),
    );
    expect(
      permissions.grants,
      isNot(contains(AgentPermissionCategory.connectorExternalWrite)),
    );
  });

  test('terminal run permission mutation is ignored', () async {
    await repository.markRunTerminalIfActive(
      id: run.id,
      status: AgentRunStatus.completed,
    );
    final terminal = await repository.getRun(run.id);

    final requestUpdate = await service.requestConfirmation(
      run: terminal,
      capability: readCapability,
    );
    final afterRequest = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(requestUpdate.metadata),
    );

    final update = await service.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.workspaceContentRead,
    );
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(update.run.metadata),
    );

    expect(afterRequest.pendingRequests, isEmpty);
    expect(update.applied, isFalse);
    expect(update.status, AgentPermissionUpdateStatus.ignoredTerminalRun);
    expect(permissions.grants, isEmpty);
    expect(permissions.denials, isEmpty);
  });

  test(
    'records a pending confirmation request without raw arguments',
    () async {
      const sensitiveDescriptionCapability = AgentCapabilityDefinition(
        name: 'agent_connector_send_message',
        description: 'Send "private account item" with sensitive-marker.',
        parameters: {
          'type': 'object',
          'properties': {
            'recipient': {'type': 'string'},
            'body': {'type': 'string'},
          },
        },
        requiredPermissionCategory:
            AgentPermissionCategory.connectorExternalWrite,
        purity: AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.expensive,
      );
      final updated = await service.requestConfirmation(
        run: run,
        capability: sensitiveDescriptionCapability,
      );
      final permissions = AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata(updated.metadata),
      );
      final encodedMetadata = updated.metadata ?? '';

      expect(permissions.pendingRequests, hasLength(1));
      expect(
        permissions.pendingRequests.single.category,
        AgentPermissionCategory.connectorExternalWrite,
      );
      expect(
        permissions.pendingRequests.single.capabilityName,
        sensitiveDescriptionCapability.name,
      );
      expect(encodedMetadata, contains('connector_external_write'));
      expect(encodedMetadata, isNot(contains('private account item')));
      expect(encodedMetadata, isNot(contains('sensitive-marker')));
      expect(encodedMetadata, isNot(contains('recipient')));
      expect(encodedMetadata, isNot(contains('body')));
    },
  );

  test('absent permission metadata preserves category defaults', () async {
    await (db.update(db.agentRuns)..where((table) => table.id.equals(run.id)))
        .write(const AgentRunsCompanion(metadata: Value('{}')));

    final updated = await repository.getRun(run.id);
    final result = service.check(run: updated, capability: readCapability);

    expect(result.decision, AgentPermissionDecision.allow);
  });

  test('corrupt run metadata never auto-allows a capability', () async {
    await (db.update(db.agentRuns)..where((table) => table.id.equals(run.id)))
        .write(const AgentRunsCompanion(metadata: Value('{not-json')));

    final updated = await repository.getRun(run.id);
    final result = service.check(run: updated, capability: readCapability);

    expect(result.decision, AgentPermissionDecision.needsConfirmation);
    final repaired = await service.requestConfirmation(
      run: updated,
      capability: readCapability,
    );
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(repaired.metadata),
    );

    expect(permissions.pendingRequests, hasLength(1));
    expect(
      permissions.pendingRequests.single.category,
      AgentPermissionCategory.workspaceContentRead,
    );
  });

  test(
    'malformed permission structures never auto-allow a capability',
    () async {
      final malformedStates = <Object?>[
        'not-a-map',
        {'version': 'three'},
        {'version': null},
        {'version': AgentPermissionState.currentVersion, 'denials': null},
        {'version': AgentPermissionState.currentVersion, 'askFirst': null},
        {'version': AgentPermissionState.currentVersion, 'pending': null},
        {'version': AgentPermissionState.currentVersion, 'scopedGrants': null},
        {
          'version': AgentPermissionState.currentVersion,
          'askFirts': [AgentPermissionCategory.workspaceContentRead.jsonName],
        },
        {
          'version': AgentPermissionState.currentVersion,
          'grants': AgentPermissionCategory.workspaceContentRead.jsonName,
        },
        {
          'version': AgentPermissionState.currentVersion,
          'grants': ['unknown_category'],
        },
        {
          'version': AgentPermissionState.currentVersion + 1,
          'grants': [AgentPermissionCategory.workspaceContentRead.jsonName],
        },
        {
          'version': AgentPermissionState.currentVersion,
          'grants': [AgentPermissionCategory.workspaceContentRead.jsonName],
          'denials': [42],
        },
        {
          'version': AgentPermissionState.currentVersion,
          'askFirst': AgentPermissionCategory.workspaceContentRead.jsonName,
        },
        {
          'version': AgentPermissionState.currentVersion,
          'scopedDenials': ['url_fetch:blocked.example/path'],
        },
        {
          'version': AgentPermissionState.currentVersion,
          'pending': 'not-a-list',
        },
      ];

      for (final malformedState in malformedStates) {
        await repository.updateRun(
          id: run.id,
          metadata: {agentPermissionsMetadataKey: malformedState},
        );
        final updated = await repository.getRun(run.id);
        final result = service.check(run: updated, capability: readCapability);

        expect(
          result.decision,
          AgentPermissionDecision.needsConfirmation,
          reason: '$malformedState',
        );
      }
    },
  );

  test('corrupt metadata keeps external writes behind confirmation', () async {
    await (db.update(db.agentRuns)..where((table) => table.id.equals(run.id)))
        .write(const AgentRunsCompanion(metadata: Value('{not-json')));

    final updated = await repository.getRun(run.id);
    final result = service.check(run: updated, capability: sendCapability);

    expect(result.decision, AgentPermissionDecision.needsConfirmation);
  });

  test('MCP call approval follows mode and trusted cached hints', () async {
    const capability = AgentCapabilityDefinition(
      name: 'agent_mcp_call',
      description: 'Call MCP tool',
      parameters: {'type': 'object'},
      requiredPermissionCategory: AgentPermissionCategory.mcpToolCall,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
      egress: [
        AgentEgressField(
          argument: 'arguments',
          kind: AgentEgressKind.requestBody,
        ),
      ],
    );
    for (final mode in <AgentAutonomyMode?>[
      null,
      AgentAutonomyMode.askEveryTime,
      AgentAutonomyMode.semiAutonomous,
      AgentAutonomyMode.fullyAutonomous,
    ]) {
      for (final hints in <(bool, bool)?>[
        (true, false),
        (false, true),
        (false, false),
        null,
      ]) {
        final policy = AgentPermissionService(
          repository,
          mcpToolLookup: (_, _) => hints == null
              ? null
              : McpTool(
                  name: 'change',
                  description: '',
                  inputSchema: const {},
                  readOnlyHint: hints.$1,
                  destructiveHint: hints.$2,
                ),
          mcpServerNameLookup: (_) => 'Home server',
        );
        await repository.updateRun(
          id: run.id,
          metadata: {
            agentPermissionsMetadataKey: mode == null
                ? AgentPermissionState.empty.toJson()
                : agentPermissionStateForAutonomy(mode).toJson(),
          },
        );
        final updated = await repository.getRun(run.id);
        final result = policy.check(
          run: updated,
          capability: capability,
          arguments: {
            'server_id': 'server-1',
            'tool': 'change',
            'arguments': {'x': 1},
          },
        );
        final ask =
            mode == null ||
            mode == AgentAutonomyMode.askEveryTime ||
            mode == AgentAutonomyMode.semiAutonomous &&
                (hints?.$1 != true || hints?.$2 == true) ||
            mode == AgentAutonomyMode.fullyAutonomous && hints?.$2 == true;
        expect(
          result.decision,
          ask
              ? AgentPermissionDecision.needsConfirmation
              : AgentPermissionDecision.allow,
          reason: '$mode $hints',
        );
        if (ask) {
          expect(result.scope, isA<String>());
          final waiting = await policy.requestConfirmation(
            run: updated,
            capability: capability,
            scope: result.scope,
          );
          final preview =
              repository.decodeMetadata(
                    waiting.metadata,
                  )[AgentPermissionService.egressPreviewMetadataKey]
                  as Map;
          expect(preview['destination'], contains('Home server'));
          expect(preview['action'], contains('change'));
        }
      }
    }
  });

  test('MCP exact-payload approval is consumed by one call', () async {
    const capability = AgentCapabilityDefinition(
      name: 'agent_mcp_call',
      description: 'Call MCP tool',
      parameters: {'type': 'object'},
      requiredPermissionCategory: AgentPermissionCategory.mcpToolCall,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
      egress: [
        AgentEgressField(
          argument: 'arguments',
          kind: AgentEgressKind.requestBody,
        ),
      ],
    );
    final policy = AgentPermissionService(repository);
    const arguments = <String, dynamic>{
      'server_id': 'server-1',
      'tool': 'change',
      'arguments': {'x': 1},
    };
    final first = policy.check(
      run: run,
      capability: capability,
      arguments: arguments,
    );
    expect(first.decision, AgentPermissionDecision.needsConfirmation);
    await policy.requestConfirmation(
      run: run,
      capability: capability,
      scope: first.scope,
    );
    await policy.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.mcpToolCall,
      scope: first.scope,
    );
    final approved = await repository.getRun(run.id);
    expect(
      policy
          .check(run: approved, capability: capability, arguments: arguments)
          .decision,
      AgentPermissionDecision.allow,
    );
    final claims = await Future.wait([
      policy.claimMcpCallApproval(
        run: approved,
        capability: capability,
        arguments: arguments,
      ),
      policy.claimMcpCallApproval(
        run: approved,
        capability: capability,
        arguments: arguments,
      ),
    ]);
    expect(claims.where((claimed) => claimed), hasLength(1));
    final consumed = await repository.getRun(run.id);
    expect(
      policy
          .check(run: consumed, capability: capability, arguments: arguments)
          .decision,
      AgentPermissionDecision.needsConfirmation,
    );
    expect(
      await policy.claimMcpCallApproval(
        run: consumed,
        capability: capability,
        arguments: arguments,
      ),
      isFalse,
    );
  });
}

class _CurrentSettingsResolver extends Fake
    implements AgentChatSettingsResolver {
  AgentChatSettings defaults = AgentChatSettings(
    autonomy: AgentAutonomyMode.fullyAutonomous,
  );

  @override
  Future<AgentChatSettings> resolve(String? overrideJson) async =>
      AgentChatSettingsOverride.decode(overrideJson).resolve(defaults);
}

class _ConversationReader extends Fake implements ConversationRepository {
  _ConversationReader(this.db);
  final AppDatabase db;

  @override
  Future<Conversation?> getConversation(int id) => (db.select(
    db.conversations,
  )..where((row) => row.id.equals(id))).getSingleOrNull();
}

class _UnusedSecureStorage extends Fake implements SecureStorageService {}

class _GuestIdentity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() => const LocalDataIdentity.guest();
}
