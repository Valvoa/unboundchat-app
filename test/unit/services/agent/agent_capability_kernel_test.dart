// SPDX-License-Identifier: MIT
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/agent_tool_fault_sink.dart';
import '../../../helpers/diagnostics_sdk_test_bridge.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:crypto/crypto.dart' show sha256;
import 'package:dio/dio.dart';
import 'package:drift/native.dart' show SqliteException, NativeDatabase;
import 'package:sqlite3/sqlite3.dart' show sqlite3;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/local_data/identity_pinned_reader.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/l10n/app_localizations_fr.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_draft.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_write_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_drive_write_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_draft_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_send_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';
import 'package:unboundchat/services/agent/runtime/schedule/deferred_cron_capability.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_provider.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  String _ensure(String name) {
    final directory = Directory(p.join(root, name));
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _ensure('tmp');

  @override
  Future<String?> getApplicationSupportPath() async => _ensure('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _ensure('docs');

  @override
  Future<String?> getApplicationCachePath() async => _ensure('cache');
}

void main() {
  late Directory tempRoot;
  late AppDatabase db;
  late AgentRunRepository repository;
  late AgentWorkspaceRepository workspaceRepository;
  late ConnectorMetadataRepository metadataRepository;
  late AgentPermissionService permissionService;
  late _RecordingExecutor executor;
  late AgentCapabilityKernel kernel;
  late AgentRun run;

  test('current autonomy restricts the next action of an active run', () async {
    final settings = _CurrentSettingsResolver();
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(_GuestIdentity.new),
        agentRunRepositoryProvider.overrideWithValue(repository),
        conversationRepositoryProvider.overrideWithValue(
          _ConversationReader(db),
        ),
        agentChatSettingsResolverProvider.overrideWithValue(settings),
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
    kernel = AgentCapabilityKernel(
      [executor],
      runRepository: repository,
      permissionService: container.read(agentPermissionServiceProvider),
    );
    expect((await kernel.execute(_call(run))).hasError, isFalse);
    await (db.update(
      db.conversations,
    )..where((row) => row.id.equals(conversationId))).write(
      ConversationsCompanion(
        agentSettings: Value(
          jsonEncode(
            AgentChatSettingsOverride(
              autonomy: AgentAutonomyMode.askEveryTime,
            ).toJson(),
          ),
        ),
      ),
    );
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final restricted = await kernel.execute(_call(run));
    expect(restricted.error, contains('requires user confirmation'));
    expect(executor.callCount, 1);
    final stored = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata((await repository.getRun(run.id)).metadata),
    );
    expect(stored.autonomy, AgentAutonomyMode.askEveryTime);
    expect(
      stored.pendingRequests.single.category,
      AgentPermissionCategory.workspaceArtifactWrite,
    );
    expect(lines.join(), contains('event=agent.capability_execution.blocked'));
    expect(lines.join(), contains('autonomy=ask_every_time'));
  });

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync(
      'agent_capability_kernel_test_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    db = createTestDatabase();
    repository = AgentRunRepository(db);
    workspaceRepository = AgentWorkspaceRepository(db);
    metadataRepository = ConnectorMetadataRepository(db);
    permissionService = AgentPermissionService(repository);
    executor = _RecordingExecutor(
      category: AgentPermissionCategory.workspaceArtifactWrite,
    );
    kernel = AgentCapabilityKernel(
      [executor],
      runRepository: repository,
      permissionService: permissionService,
    );
    run = await repository.createRun(
      query: 'test query',
      title: 'test run',
      metadata: {'researchModel': 'test-model'},
    );
  });

  tearDown(() async {
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  // Ask every time pauses writes while workspace reads still run.
  Future<void> pinAskFirst(AgentPermissionCategory category) async {
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentChatSettings(
          permissionModes: {category: AgentPermissionMode.askFirst},
        ).toPermissionState().toJson(),
      },
    );
    run = await repository.getRun(run.id);
  }

  test('execution scope snapshots and freezes advertised names', () {
    final names = {'agent_test_capability'};
    final scope = AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: names,
    );

    names.clear();

    expect(scope.advertises('agent_test_capability'), isTrue);
    expect(scope.advertisedCapabilityNames.clear, throwsUnsupportedError);
  });

  test(
    'missing execution scope fails closed before permission or execution',
    () async {
      final result = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_test_capability',
          arguments: const {},
          executionScope: null,
        ),
      );

      expect(
        result.data['error_type'],
        agentCapabilityExecutionScopeMissingErrorType,
      );
      expect(executor.callCount, 0);
      expect(await repository.getSteps(run.id), isEmpty);
    },
  );

  group('blocked terminal capability diagnostics', () {
    const blockedEvent = 'agent.capability_execution.blocked';
    late List<String> localLines;
    late List<Map<String, Object?>> structuredFields;

    setUp(() {
      localLines = [];
      structuredFields = [];
      final logger = AppLogger.instance;
      logger.installSessionSink(localLines.add);
      logger.installBreadcrumbSink((event, {category, type, data}) {
        if (event == blockedEvent) structuredFields.add(data!);
      });
      addTearDown(logger.clearSessionSink);
      addTearDown(logger.clearBreadcrumbSink);
    });

    String blockedLine() =>
        localLines.singleWhere((line) => line.contains('event=$blockedEvent'));

    const unregisteredName = 'patient_alice_tool';
    for (final (name, condition, scope, errorType) in [
      (
        unregisteredName,
        'advertised without a definition',
        AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: const {unregisteredName},
        ),
        agentCapabilityNotAdvertisedErrorType,
      ),
      (
        unregisteredName,
        'missing execution scope',
        null,
        agentCapabilityExecutionScopeMissingErrorType,
      ),
      (
        unregisteredName,
        'a scope that does not advertise it',
        AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: const {},
        ),
        agentCapabilityNotAdvertisedErrorType,
      ),
      (
        'read_file',
        'an advertised built-in without a definition',
        AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: const {'read_file'},
        ),
        agentCapabilityNotAdvertisedErrorType,
      ),
    ]) {
      test(
        'uses unknown_tool for unregistered $name with $condition',
        () async {
          final result = await kernel.execute(
            AgentCapabilityCall(
              run: run,
              name: name,
              arguments: const {},
              executionScope: scope,
            ),
          );

          expect(result.data['error_type'], errorType);
          expect(structuredFields.single['name'], 'unknown_tool');
          final line = blockedLine();
          expect(line, contains('name=unknown_tool'));
          expect(line, isNot(contains(name)));
        },
      );
    }

    void expectRegisteredBlockedDiagnostics() {
      expect(structuredFields.single['name'], executor.definition.name);
      final line = blockedLine();
      // Match the master line byte for byte with this invocation's timing.
      final timestamp = RegExp(
        r'^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}[+-]\d{2}:\d{2}\]',
      ).stringMatch(line);
      final durationMs = structuredFields.single['durationMs'];
      expect(
        line,
        '$timestamp WARNING [AGENT] Agent event '
        'event=agent.capability_execution.blocked name=agent_test_capability '
        'reason=permission_denied errorCode=permission_denied phase=permission '
        'origin=kernel_execution_scope durationMs=$durationMs attempt=1',
      );
    }

    test('preserves the registered capability name and local line', () async {
      await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: executor.definition.name,
          arguments: const {},
          executionScope: null,
        ),
      );

      expectRegisteredBlockedDiagnostics();
    });

    test('registered but unadvertised capability fails closed', () async {
      final result = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_test_capability',
          arguments: const {},
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: const {'agent_other_capability'},
          ),
        ),
      );

      expect(result.data['error_type'], agentCapabilityNotAdvertisedErrorType);
      expect(executor.callCount, 0);
      expect(await repository.getSteps(run.id), isEmpty);
      expectRegisteredBlockedDiagnostics();
    });
  });

  test(
    'runtime tier mismatch fails closed even when name is advertised',
    () async {
      final result = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_test_capability',
          arguments: const {},
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.chat,
            advertisedCapabilityNames: const {'agent_test_capability'},
          ),
        ),
      );

      expect(result.data['error_type'], agentCapabilityTierMismatchErrorType);
      expect(executor.callCount, 0);
      expect(await repository.getSteps(run.id), isEmpty);
    },
  );

  test('unsafe chat-tier registry is rejected in release code paths', () {
    expect(
      () => AgentCapabilityKernel(
        [
          _RecordingExecutor(
            category: AgentPermissionCategory.connectorExternalWrite,
            tier: AgentCapabilityTier.chat,
          ),
        ],
        runRepository: repository,
        permissionService: permissionService,
      ),
      throwsStateError,
    );
  });

  test('needs-confirmation does not execute or record skipped audit', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await pinAskFirst(AgentPermissionCategory.workspaceArtifactWrite);
    final result = await kernel.execute(_call(run));

    expect(result.hasError, isTrue);
    expect(result.error, contains('requires user confirmation'));
    final blocked = logs.singleWhere(
      (line) => line.contains('event=agent.capability_execution.blocked'),
    );
    expect(blocked, contains('reason=permission_denied'));
    expect(blocked, contains('errorCode=permission_denied'));
    expect(
      logs.join(),
      isNot(contains('event=agent.capability_execution.failed')),
    );
    expect(executor.callCount, 0);

    final updated = await repository.getRun(run.id);
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(updated.metadata),
    );
    expect(permissions.pendingRequests, hasLength(1));
    expect(
      permissions.pendingRequests.single.category,
      AgentPermissionCategory.workspaceArtifactWrite,
    );

    final steps = await repository.getSteps(run.id);
    expect(steps, isEmpty);
    final persisted = updated.metadata ?? '';
    expect(persisted, isNot(contains('private search text')));
    expect(persisted, isNot(contains('secret-token')));
  });

  test('web search executes by default without an explicit grant', () async {
    final webExecutor = _RecordingExecutor(
      category: AgentPermissionCategory.webSearch,
    );
    final webKernel = AgentCapabilityKernel(
      [webExecutor],
      runRepository: repository,
      permissionService: permissionService,
    );

    final result = await webKernel.execute(_call(run));

    expect(result.hasError, isFalse);
    expect(webExecutor.callCount, 1);
    final steps = await repository.getSteps(run.id);
    expect(steps, hasLength(1));
    final output = jsonDecode(steps.single.outputJson!) as Map<String, dynamic>;
    expect(output['permissionDecision'], AgentPermissionDecision.allow.name);
  });

  test('the executor receives the tool-call id of the call', () async {
    final webExecutor = _RecordingExecutor(
      category: AgentPermissionCategory.webSearch,
    );
    final webKernel = AgentCapabilityKernel(
      [webExecutor],
      runRepository: repository,
      permissionService: permissionService,
    );
    final source = _call(run);

    final result = await webKernel.execute(
      AgentCapabilityCall(
        run: source.run,
        name: source.name,
        arguments: source.arguments,
        executionScope: source.executionScope,
        toolCallId: 'call_a#0',
        resumesPausedCall: true,
        modelId: source.modelId,
      ),
    );

    expect(result.hasError, isFalse);
    expect(webExecutor.lastCall?.toolCallId, 'call_a#0');
    expect(webExecutor.lastCall?.resumesPausedCall, isTrue);
  });

  test('explicit denial does not execute and records skipped step', () async {
    await pinAskFirst(AgentPermissionCategory.workspaceArtifactWrite);
    await permissionService.denyForRun(
      runId: run.id,
      category: AgentPermissionCategory.workspaceArtifactWrite,
    );

    final result = await kernel.execute(_call(run));

    expect(result.hasError, isTrue);
    expect(result.error, contains('Permission denied'));
    expect(executor.callCount, 0);

    final steps = await repository.getSteps(run.id);
    expect(steps, hasLength(1));
    expect(steps.single.status, AgentRunStepStatus.skipped);
    final output = jsonDecode(steps.single.outputJson!) as Map<String, dynamic>;
    expect(output['permissionDecision'], AgentPermissionDecision.deny.name);
    expect(output['errorType'], 'permission_denied');
  });

  test(
    'late allow after denial is ignored and stale retry stays skipped',
    () async {
      await pinAskFirst(AgentPermissionCategory.workspaceArtifactWrite);
      await kernel.execute(_call(run));
      await permissionService.denyForRun(
        runId: run.id,
        category: AgentPermissionCategory.workspaceArtifactWrite,
      );

      final update = await permissionService.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.workspaceArtifactWrite,
      );
      final result = await kernel.execute(_call(run));

      expect(update.applied, isFalse);
      expect(
        update.status,
        AgentPermissionUpdateStatus.ignoredPreviouslyDenied,
      );
      expect(result.hasError, isTrue);
      expect(result.error, contains('Permission denied'));
      expect(executor.callCount, 0);

      final updated = await repository.getRun(run.id);
      final permissions = AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata(updated.metadata),
      );
      expect(
        permissions.denials,
        contains(AgentPermissionCategory.workspaceArtifactWrite),
      );
      expect(
        permissions.grants,
        isNot(contains(AgentPermissionCategory.workspaceArtifactWrite)),
      );
    },
  );

  test(
    'allow grant executes stale retry and persists sanitized output',
    () async {
      await pinAskFirst(AgentPermissionCategory.workspaceArtifactWrite);
      await kernel.execute(_call(run));
      await permissionService.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.workspaceArtifactWrite,
      );

      final result = await kernel.execute(_call(run));

      expect(result.hasError, isFalse);
      expect(executor.callCount, 1);
      expect(result.data['content'], 'sensitive result body');

      final steps = await repository.getSteps(run.id);
      expect(steps, hasLength(1));
      expect(steps.single.status, AgentRunStepStatus.completed);
      final output =
          jsonDecode(steps.single.outputJson!) as Map<String, dynamic>;
      expect(output['permissionDecision'], AgentPermissionDecision.allow.name);
      final encoded = jsonEncode(output);
      expect(encoded, contains('resultKeys'));
      expect(encoded, isNot(contains('sensitive result body')));
      expect(encoded, isNot(contains('https://example.com')));
      expect(encoded, isNot(contains('secret-token')));
    },
  );

  test('session sink logs only capability metadata', () async {
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await permissionService.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.workspaceArtifactWrite,
    );

    final result = await kernel.execute(_call(run));

    expect(result.hasError, isFalse);
    final logs = logLines.join('\n');
    expect(logs, contains('[AGENT] Capability start'));
    expect(logs, contains('argKeys=other,other'));
    expect(logs, contains('[AGENT] Capability finish'));
    expect(logs, isNot(contains('private search text')));
    expect(logs, isNot(contains('sensitive result body')));
    expect(logs, isNot(contains('https://example.com')));
    expect(logs, isNot(contains('secret-token')));
  });

  group('capability start argument keys', () {
    const startedEvent = 'agent.capability_execution.started';
    const expectedKeys = {'argKey0': 'query', 'argKey1': 'other'};
    late AppLogger logger;
    late List<Map<String, Object?>> breadcrumbs;

    setUp(() {
      final previousLogger = AppLogger.instance;
      logger = AppLogger.forTesting(
        logFile: File(p.join(tempRoot.path, 'capability.log')),
      );
      AppLogger.instanceForTesting = logger;
      addTearDown(() => AppLogger.instanceForTesting = previousLogger);
      breadcrumbs = [];
      logger.installBreadcrumbSink((event, {category, type, data}) {
        if (event == startedEvent) breadcrumbs.add(data!);
      });
      addTearDown(logger.clearBreadcrumbSink);
    });

    Future<void> executeWithSchema(
      _ArgumentKeyExecutor executor,
      Map<String, dynamic> arguments,
    ) async {
      final loggingKernel = AgentCapabilityKernel(
        [executor],
        runRepository: repository,
        permissionService: permissionService,
      );
      await permissionService.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.workspaceArtifactWrite,
      );

      final result = await loggingKernel.execute(
        _driveCall(run, executor.definition.name, arguments),
      );
      expect(result.hasError, isFalse);
    }

    Future<Map<String, String>> eventArgKeys() async {
      final line = const LineSplitter()
          .convert(await logger.getLogContent())
          .singleWhere((line) => line.contains(' event=$startedEvent '));
      return {
        for (final match in RegExp(r'\b(argKey\d+)=([^\s]+)').allMatches(line))
          match.group(1)!: match.group(2)!,
      };
    }

    Map<String, Object?> breadcrumbArgKeys() => {
      for (final entry in breadcrumbs.single.entries)
        if (entry.key.startsWith('argKey')) entry.key: entry.value,
    };

    Future<void> executeQueryCase() => executeWithSchema(
      _ArgumentKeyExecutor('agent_test_query', 'query'),
      {'query': 'test', 'patient_alice_hiv': true},
    );

    test('local structured event uses only schema keys and other', () async {
      await executeQueryCase();
      expect(await eventArgKeys(), expectedKeys);
    });

    test('breadcrumb data uses only schema keys and other', () async {
      await executeQueryCase();
      expect(breadcrumbArgKeys(), expectedKeys);
    });

    test('resolves argument keys against the path capability schema', () async {
      await executeWithSchema(_ArgumentKeyExecutor('agent_test_path', 'path'), {
        'query': 'test',
        'path': '/chat/test.txt',
      });

      const expected = {'argKey0': 'other', 'argKey1': 'path'};
      expect(await eventArgKeys(), expected, reason: 'Kernel start event');
      expect(breadcrumbArgKeys(), expected, reason: 'Kernel start breadcrumb');
    });
  });

  for (final (error, reason) in <(Object, String)>[
    (
      FileSystemException(
        'PRIVATE_STORAGE_MESSAGE',
        '/PRIVATE_PATH',
        OSError('PRIVATE_OS_MESSAGE', Platform.isWindows ? 112 : 28),
      ),
      'disk_full',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 5 : 13)),
      'access_denied',
    ),
    (const FileSystemException('', '', OSError('', 2)), 'missing_path'),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 32 : 16)),
      'file_busy',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 19 : 30)),
      'read_only',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 123 : 20)),
      'invalid_path',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 4 : 24)),
      'handle_limit',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 1117 : 5)),
      'filesystem_io',
    ),
    (const FileSystemException('PRIVATE_PATH'), 'filesystem_error'),
    (
      SqliteException(message: 'PRIVATE_SQL', extendedResultCode: 14),
      'sqlite_cannot_open',
    ),
    (
      SqliteException(message: 'PRIVATE_SQL', extendedResultCode: 3),
      'access_denied',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 13,
        causingStatement: 'PRIVATE_STATEMENT',
      ),
      'disk_full',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 5,
        causingStatement: null,
      ),
      'sqlite_busy',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 10,
        causingStatement: null,
      ),
      'sqlite_io',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 11,
        causingStatement: null,
      ),
      'sqlite_corrupt',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 19,
        causingStatement: null,
      ),
      'sqlite_constraint',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 1,
        causingStatement: null,
      ),
      'sqlite_error',
    ),
  ]) {
    test('storage failure $reason logs cause and returns recovery', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final failing = AgentCapabilityKernel(
        [_ThrowingExecutor(error)],
        runRepository: repository,
        permissionService: permissionService,
      );
      final result = await failing.execute(_call(run));
      expect(result.faultCode, 'storage_failed');
      expect(result.errorOrigin, 'kernel.executor.storage.$reason');
      expect(
        result.data['hint'],
        isA<String>().having((s) => s.isNotEmpty, 'nonempty', true),
      );
      if (reason == 'disk_full') {
        expect(result.data['recovery_action'], 'free_device_storage');
      }
      if (reason == 'sqlite_error') {
        expect(result.data['hint'], 'Wait a moment and try again.');
      }
      final log = lines.join('\n');
      expect(log, contains('event=agent.capability_execution.failed'));
      expect(log, contains('origin=kernel_executor_storage_$reason'));
      expect(log, isNot(contains('PRIVATE')));
      expect(result.error, isNot(contains('PRIVATE')));
    });
  }
  test(
    'audit storage failure returns an unknown effect and terminal log',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final operation = _RecordingExecutor(
        category: AgentPermissionCategory.workspaceContentRead,
      );
      final failing = AgentCapabilityKernel(
        [operation],
        runRepository: _FailingAuditRepository(db),
        permissionService: permissionService,
      );
      final result = await failing.execute(_call(run));
      expect(result.faultCode, 'storage_failed');
      expect(result.errorOrigin, 'kernel.persistence.storage.disk_full');
      expect(operation.callCount, 1);
      expect(result.unknownEffect, true);
      expect(result.data['outcome_unknown'], true);
      expect(result.data['recovery_action'], 'free_device_storage');
      final log = lines.join('\n');
      expect(log, contains('event=agent.capability_execution.failed'));
      expect(log, contains('origin=kernel_persistence_storage_disk_full'));
      expect(log, isNot(contains('PRIVATE')));
    },
  );
  test(
    'background SQLite lock retains storage recovery through kernel',
    () async {
      final directory = await Directory(
        'build',
      ).createTemp('capability-drift-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/private.sqlite');
      final background = AppDatabase.forTesting(
        NativeDatabase.createInBackground(file),
      );
      addTearDown(background.close);
      await background.customSelect('SELECT 1').get();
      final competing = sqlite3.open(file.path);
      addTearDown(competing.close);
      competing.execute('BEGIN EXCLUSIVE');
      addTearDown(() => competing.execute('ROLLBACK'));
      Object? remoteError;
      await expectLater(
        background.customSelect('SELECT * FROM sqlite_master').get(),
        throwsA(
          predicate<Object>((error) {
            remoteError = error;
            return true;
          }),
        ),
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final failing = AgentCapabilityKernel(
        [_ThrowingExecutor(remoteError!)],
        runRepository: repository,
        permissionService: permissionService,
      );
      final sink = _FaultSink();
      final capture = AgentToolCapture(
        trace: const NoopAgentRunTrace(),
        callId: 'storage-lock',
        name: 'read_file',
        arguments: {},
        sink: () => sink,
      );
      final result = await capture.run(() => failing.execute(_call(run)));
      expect(sink.faults.single.faultCode, 'storage_failed');
      expect(sink.faults.single.origin, 'kernel.executor.storage.sqlite_busy');
      expect(result.faultCode, 'storage_failed');
      expect(result.errorOrigin, 'kernel.executor.storage.sqlite_busy');
      expect(result.data['hint'], isNotEmpty);
      expect(lines.join(), contains('event=agent.capability_execution.failed'));
      expect(
        lines.join(),
        contains('origin=kernel_executor_storage_sqlite_busy'),
      );
      expect(lines.join(), isNot(contains('private.sqlite')));
    },
  );

  test('storage recovery uses the current app locale', () async {
    final strings = AppLocalizationsFr();
    final failing = AgentCapabilityKernel(
      [
        _ResultExecutor(
          const AgentCapabilityResult(
            data: {'error_type': 'workspace_revision_conflict'},
            error: 'workspace_revision_conflict',
          ),
        ),
      ],
      runRepository: repository,
      permissionService: permissionService,
      localizations: () => strings,
    );
    final result = await failing.execute(_call(run));
    expect(result.data['hint'], strings.agentFailureRecoveryReloadAndRetry);
    expect(result.errorOrigin, 'kernel.result.storage.revision_conflict');
  });
  test('failure audit uses stable codes even for uncoded errors', () async {
    final codedKernel = AgentCapabilityKernel(
      [
        _ThrowingExecutor(
          const AgentUiAnnotationException(
            'private model output',
            reason: AgentOcrFailureReason.parseFailed,
          ),
        ),
      ],
      runRepository: repository,
      permissionService: permissionService,
    );

    final codedResult = await codedKernel.execute(_call(run));
    expect(codedResult.hasError, isTrue);
    var steps = await repository.getSteps(run.id);
    var output = jsonDecode(steps.single.outputJson!) as Map<String, dynamic>;
    expect(output['errorType'], 'parse_failed');
    expect(output['errorCode'], 'parse_failed');

    final plainKernel = AgentCapabilityKernel(
      [_ThrowingExecutor(StateError('private model output'))],
      runRepository: repository,
      permissionService: permissionService,
    );

    final plainResult = await plainKernel.execute(_call(run));
    expect(plainResult.hasError, isTrue);
    steps = await repository.getSteps(run.id);
    output = jsonDecode(steps.last.outputJson!) as Map<String, dynamic>;
    expect(output['errorType'], 'tool_state_invalid');
    expect(output['errorCode'], 'tool_state_invalid');
  });

  for (final (token, expected, outcome) in [
    ('invalid_field_values', 'arguments_missing', 'failed'),
    ('http_not_found', 'http_404', 'failed'),
    ('network_failed', 'network_unreachable', 'failed'),
    ('unsupported_content_type', 'unsupported_format', 'failed'),
    ('page_too_large', 'too_large', 'failed'),
    ('response_format_invalid', 'parse_failed', 'failed'),
    ('pdf_read_unavailable', 'sandbox_failed', 'failed'),
    ('pdf_read_timed_out', 'timeout', 'timed_out'),
    ('web_extract_cache_unavailable', 'storage_failed', 'failed'),
    ('agent_skill_revision_conflict', 'storage_failed', 'failed'),
    ('workspace_mount_unavailable', 'storage_failed', 'failed'),
    ('workspace_revision_conflict', 'storage_failed', 'failed'),
    ('pdf_source_changed', 'storage_failed', 'failed'),
    ('agent_session_sql_failed', 'storage_failed', 'failed'),
    ('redirect_permission_required', 'permission_denied', 'blocked'),
  ]) {
    test('reader fault $token logs its precise terminal event', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final failing = AgentCapabilityKernel(
        [
          _ResultExecutor(
            AgentCapabilityResult(
              data: {
                'error_type': token,
                'url': 'https://PRIVATE_URL_SENTINEL.example/page',
                'content': 'PRIVATE_PAGE_SENTINEL',
              },
              error: 'PRIVATE_CAUSE_SENTINEL',
            ),
          ),
        ],
        runRepository: repository,
        permissionService: permissionService,
      );
      final result = await failing.execute(_call(run));
      expect(result.faultCode, expected);
      final steps = await repository.getSteps(run.id);
      final saved = jsonDecode(steps.last.outputJson!) as Map<String, dynamic>;
      expect(saved['errorType'], token);
      expect(saved['errorCode'], expected);
      expect(saved['safeResultFields']['error_type'], token);
      expect(jsonEncode(saved), isNot(contains('PRIVATE_CAUSE_SENTINEL')));
      expect(jsonEncode(saved), isNot(contains('PRIVATE_URL_SENTINEL')));
      expect(jsonEncode(saved), isNot(contains('PRIVATE_PAGE_SENTINEL')));

      final log = lines.join('\n');
      expect(log, contains('event=agent.capability_execution.$outcome'));
      expect(log, contains('errorCode=$expected'));
      expect(log, isNot(contains('PRIVATE_CAUSE_SENTINEL')));
    });
  }
  test(
    'returned errors log a failed outcome with a stable cause code',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final failing = AgentCapabilityKernel(
        [
          _ResultExecutor(
            const AgentCapabilityResult(
              data: {'error_type': 'dns_lookup_failed'},
              error: 'private DNS cause',
            ),
          ),
        ],
        runRepository: repository,
        permissionService: permissionService,
      );
      final result = await failing.execute(_call(run));
      expect(result.faultCode, 'dns_failed');
      expect(result.errorCause, 'private DNS cause');
      final logs = lines.join('\n');
      expect(logs, contains('event=agent.capability_execution.failed'));
      expect(logs, isNot(contains('event=agent.capability_execution.ok')));
      expect(logs, isNot(contains('private DNS cause')));
    },
  );

  test(
    'code errors in successful result envelopes still log failure',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final failing = AgentCapabilityKernel(
        [
          _ResultExecutor(
            AgentCapabilityResult.ok({
              'error': {'name': 'SyntaxError', 'message': 'bad code'},
            }),
          ),
        ],
        runRepository: repository,
        permissionService: permissionService,
      );
      await failing.execute(_call(run));
      expect(
        lines.join('\n'),
        contains('event=agent.capability_execution.failed'),
      );
      expect(
        lines.join('\n'),
        isNot(contains('event=agent.capability_execution.ok')),
      );
    },
  );

  for (final invalid in [false, true]) {
    test(
      'schema cause records ${invalid ? 'invalid' : 'missing'} field name',
      () async {
        final checked = AgentCapabilityKernel(
          [_SchemaExecutor()],
          runRepository: repository,
          permissionService: permissionService,
        );
        final result = await checked.execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_test_capability',
            arguments: invalid ? {'path': 987654} : {},
            executionScope: checked.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
          ),
        );
        expect(
          result.faultCode,
          invalid ? 'arguments_invalid' : 'arguments_missing',
        );
        expect(result.errorOrigin, 'kernel.arguments.path');
        expect(result.errorOrigin, isNot(contains('987654')));
        expect(result.errorCause, isNot(contains('987654')));
      },
    );
  }

  test('cronjob skills item keeps the immediate wire sentinel', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    const identity = LocalDataIdentity.guest();
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(_GuestIdentity.new),
        runtimeScheduleEngineProvider.overrideWith(
          (_) => throw StateError('Invalid arguments reached the scheduler'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final checked = AgentCapabilityKernel(
      [
        DeferredCronCapability(
          container.read(identityPinnedReaderProvider(identity)),
        ),
      ],
      runRepository: repository,
      permissionService: permissionService,
    );
    final sink = _FaultSink();
    const arguments = {
      'action': 'create',
      'skills': [7],
    };
    final capture = AgentToolCapture(
      trace: const NoopAgentRunTrace(),
      callId: 'cron',
      name: 'cronjob',
      arguments: arguments,
      sink: () => sink,
    );
    await capture.run(() async {
      final result = await checked.execute(
        AgentCapabilityCall(
          run: run,
          name: 'v2_cronjob_manage',
          arguments: arguments,
          executionScope: checked.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
        ),
      );
      expect(result.faultCode, AgentFaultCode.argumentsInvalid);
      expect(result.errorOrigin, 'kernel.arguments.skills[0]');
      capture.cause(AgentFaultClassifier.capability(result, 'cronjob')!);
      capture.finish(status: AgentTraceStatus.error, result: result.error!);
    });
    expect(
      lines.singleWhere(
        (line) => line.contains('event=agent.capability_execution.failed'),
      ),
      contains('origin=invalid_token'),
    );

    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    });
    var clock = DateTime.utc(2026, 11, 22);
    final sent = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => clock,
      authBootstrap: () async => null,
      rpc: (_, params) async {
        if (params['p_event'] == 'agent.tool_fault.failed') sent.add(params);
        return 'recorded';
      },
    );
    addTearDown(analytics.dispose);
    await analytics.initialize();
    await analytics.recordAgentToolFault(sink.faults.single);
    final queued = analytics.pendingLogsForTesting.single;
    clock = clock.add(const Duration(minutes: 10));
    await analytics.flushForTesting();
    expect([
      queued['fields'],
      sent.single['p_fields'],
    ], everyElement(containsPair('origin', 'kernel_arguments')));
  });

  test(
    'kernel timeout stays unknown for model and uses a timeout log',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final timed = AgentCapabilityKernel(
        [_ThrowingExecutor(TimeoutException('private deadline cause'))],
        runRepository: repository,
        permissionService: permissionService,
      );
      final result = await timed.execute(_call(run));
      expect(result.faultCode, 'timeout');
      expect(result.data['outcome_unknown'], true);
      expect(result.unknownEffect, true);
      expect(result.errorCause, contains('private deadline cause'));
      expect(
        lines.join('\n'),
        contains('event=agent.capability_execution.timed_out'),
      );
      expect(
        lines.join('\n'),
        isNot(contains('event=agent.capability_execution.failed')),
      );
    },
  );

  test('returned cancellation is visible without a failure event', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final cancelled = AgentCapabilityKernel(
      [
        _ResultExecutor(
          const AgentCapabilityResult(
            data: {'cancelled': true},
            error: 'PRIVATE_CANCEL_CANARY',
          ),
        ),
      ],
      runRepository: repository,
      permissionService: permissionService,
    );
    final result = await cancelled.execute(_call(run));
    expect(result.hasError, isTrue);
    final terminal = lines.singleWhere(
      (line) => line.contains('event=agent.capability_execution.cancelled'),
    );
    expect(terminal, contains('reason=cancelled'));
    expect(
      lines.join(),
      isNot(contains('event=agent.capability_execution.failed')),
    );
    expect(lines.join(), isNot(contains('PRIVATE_CANCEL_CANARY')));
  });

  for (final withCapture in [false, true]) {
    test('kernel delivery parity capture=$withCapture', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      SharedPreferences.setMockInitialValues({});
      var now = DateTime.utc(2026, 11, 12);
      final rows = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        clock: () => now,
        rpc: (_, params) async {
          rows.add(params);
          return 'recorded';
        },
      );
      await analytics.setEnabled(true);
      await analytics.initialize();
      await analytics.flushForTesting();
      rows.clear();
      final sentry = _DeliverySentry(analytics);
      final sink = AnalyticsAgentToolFaultSink(
        analytics: analytics,
        sentry: sentry,
        clock: () => now,
      );
      addTearDown(() async {
        sink.dispose();
        await analytics.setEnabled(false);
        sentry.dispose();
      });
      final capture = AgentToolCapture(
        trace: const NoopAgentRunTrace(),
        callId: 'call',
        name: 'read_file',
        arguments: {},
        sink: () => sink,
      );
      final failing = AgentCapabilityKernel(
        [
          _ResultExecutor(
            const AgentCapabilityResult(
              data: {'error_type': 'not_found'},
              error: 'PRIVATE',
            ),
          ),
        ],
        runRepository: repository,
        permissionService: permissionService,
      );
      Future<void> invoke() async {
        final result = await failing.execute(_call(run));
        if (withCapture) {
          capture.cause(AgentFaultClassifier.capability(result, 'read_file')!);
          capture.finish(status: AgentTraceStatus.error, result: result.error!);
        }
      }

      if (withCapture) {
        await capture.run(invoke);
      } else {
        await invoke();
      }
      expect(
        lines.where(
          (s) => s.contains('event=agent.capability_execution.failed'),
        ),
        hasLength(1),
      );
      await sink.flush();
      final faults = analytics.pendingLogsForTesting.where(
        (row) => row['event'] == 'agent.tool_fault.failed',
      );
      expect(faults, hasLength(withCapture ? 1 : 0));
      if (withCapture) expect(faults.single['fields']['count'], '1');
      expect(sentry.events, hasLength(withCapture ? 1 : 0));
      now = now.add(const Duration(minutes: 10));
      await analytics.flushForTesting();
      expect(
        rows.where((row) => row['p_event'] == 'agent.tool_fault.failed'),
        hasLength(withCapture ? 1 : 0),
      );
      expect(jsonEncode(rows), isNot(contains('PRIVATE')));
      expect(
        jsonEncode(sentry.events.map((event) => event.toJson()).toList()),
        isNot(contains('PRIVATE')),
      );
      expect(lines.join(), isNot(contains('PRIVATE')));
    });
  }

  for (final withCapture in [false, true]) {
    for (final withError in [false, true]) {
      test(
        'boundary verdict success false error=$withError capture=$withCapture',
        () async {
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final sink = _FaultSink();
          final capture = AgentToolCapture(
            trace: const NoopAgentRunTrace(),
            callId: 'boundary',
            name: 'agent_test_capability',
            arguments: {},
            sink: () => sink,
          );
          final checked = AgentCapabilityKernel(
            [
              _ResultExecutor(
                AgentCapabilityResult(
                  data: {
                    'success': false,
                    if (withError) 'error': 'PRIVATE_BOUNDARY',
                    if (withError) 'error_type': 'not_found',
                  },
                  error: withError ? 'PRIVATE_BOUNDARY' : null,
                ),
              ),
            ],
            runRepository: repository,
            permissionService: permissionService,
          );
          final guardrails = ToolCallGuardrailController(hardStopEnabled: true);
          Future<void> invoke() async {
            // Observe the private counter through its public notice: only the
            // second consecutive failure announces a failure count of two.
            for (var attempt = 1; attempt <= 2; attempt++) {
              final result = await checked.execute(_call(run));
              final outcome = ToolExecutionOutcome.fromKernel(
                KernelInvocationResult(
                  kernelName: 'agent_test_capability',
                  result: result,
                  purity: AgentCapabilityPurity.sideEffecting,
                  dispatched: true,
                ),
              );
              expect(result.hasError, withError);
              expect(
                (await repository.getSteps(run.id)).last.status,
                withError
                    ? AgentRunStepStatus.failed
                    : AgentRunStepStatus.completed,
              );
              expect(
                outcome.outcome,
                withError ? SessionToolOutcome.error : SessionToolOutcome.ok,
              );
              final decision = guardrails.afterCall(
                'agent_test_capability',
                {},
                ToolExecutionOutcomeView(outcome.content, outcome.outcome),
              );
              expect(
                decision.notice,
                withError && attempt == 2
                    ? contains('has failed 2 times with identical arguments')
                    : isNull,
              );
              expect(
                lines.where(
                  (line) =>
                      line.contains('event=agent.capability_execution.failed'),
                ),
                hasLength(withError ? attempt : 0),
              );
              if (withError && withCapture) {
                capture.cause(
                  AgentFaultClassifier.capability(
                    result,
                    'agent_test_capability',
                  )!,
                );
              }
              if (attempt == 2 && withCapture) {
                capture.finish(
                  status: withError
                      ? AgentTraceStatus.error
                      : AgentTraceStatus.ok,
                  result: outcome.content,
                );
              }
            }
          }

          if (withCapture) {
            await capture.run(invoke);
          } else {
            await invoke();
          }
          expect(sink.faults, hasLength(withError && withCapture ? 2 : 0));
          expect(lines.join(), isNot(contains('PRIVATE_BOUNDARY')));
        },
      );
    }
  }

  for (final status in ['skipped', 'declined', 'no_op']) {
    test('intentional $status emits no kernel failure', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final skipping = AgentCapabilityKernel(
        [
          _ResultExecutor(
            AgentCapabilityResult.ok({'success': false, 'status': status}),
          ),
        ],
        runRepository: repository,
        permissionService: permissionService,
      );
      final result = await skipping.execute(_call(run));
      expect(result.hasError, isFalse);
      expect(result.faultCode, isNull);
      expect(
        lines.where(
          (line) => line.contains('event=agent.capability_execution.failed'),
        ),
        isEmpty,
      );
    });
  }

  test('two kernel failures with the same pair each reach the sink', () async {
    final sink = _FaultSink();
    final capture = AgentToolCapture(
      trace: const NoopAgentRunTrace(),
      callId: 'batch',
      name: 'read_file',
      arguments: {},
      sink: () => sink,
    );
    final failing = AgentCapabilityKernel(
      [
        _ResultExecutor(
          const AgentCapabilityResult(
            data: {'success': false, 'error_type': 'not_found'},
            error: 'PRIVATE',
          ),
        ),
      ],
      runRepository: repository,
      permissionService: permissionService,
    );
    await capture.run(() async {
      final first = await failing.execute(_call(run));
      capture.cause(AgentFaultClassifier.capability(first, 'read_file')!);
      final second = await failing.execute(_call(run));
      capture.cause(AgentFaultClassifier.capability(second, 'read_file')!);
      capture.finish(status: AgentTraceStatus.error, result: second.error!);
    });
    expect(sink.faults, hasLength(2));
    expect(sink.faults.map((fault) => fault.faultCode).toSet(), {'not_found'});
    expect(sink.faults.map((fault) => fault.origin).toSet(), {'kernel.result'});
  });

  test('typed exception reaches the model but stays out of logs', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final throwing = AgentCapabilityKernel(
      [_ThrowingExecutor(StateError('stale revision 7; re-read first'))],
      runRepository: repository,
      permissionService: permissionService,
    );

    final result = await throwing.execute(_call(run));

    expect(result.error, contains('stale revision 7'));
    expect(result.data['hint'], contains('Re-read'));
    expect(lines.join('\n'), isNot(contains('stale revision 7')));
    final failure = lines.singleWhere(
      (line) => line.contains('event=agent.capability_execution.failed'),
    );
    expect(failure, contains('reason=tool_state_invalid'));
    expect(failure, contains('errorCode=tool_state_invalid'));
    expect(failure, contains('origin=kernel_executor'));
  });

  test('named argument error gives the model a repair hint', () async {
    final throwing = AgentCapabilityKernel(
      [_ThrowingExecutor(ArgumentError.value(null, 'file_id', 'missing'))],
      runRepository: repository,
      permissionService: permissionService,
    );

    final result = await throwing.execute(_call(run));

    expect(result.error, contains('file_id'));
    expect(result.data['hint'], contains('file_id'));
  });

  test('transient connector 503 retries one pure read', () async {
    final transient = _TransientExecutor(AgentCapabilityPurity.pureRead);
    final retrying = AgentCapabilityKernel(
      [transient],
      runRepository: repository,
      permissionService: permissionService,
    );

    final result = await retrying.execute(_call(run));

    expect(result.hasError, isFalse);
    expect(transient.callCount, 2);
  });

  test('transient connector 503 never retries a side effect', () async {
    final transient = _TransientExecutor(AgentCapabilityPurity.sideEffecting);
    final retrying = AgentCapabilityKernel(
      [transient],
      runRepository: repository,
      permissionService: permissionService,
    );

    final result = await retrying.execute(_call(run));

    expect(result.hasError, isTrue);
    expect(transient.callCount, 1);
  });

  test(
    'external action guard blocks unconfirmed and mismatched drafts',
    () async {
      final now = DateTime.utc(2026, 6, 8, 12);
      final draft = await repository.createExternalActionDraft(
        runId: run.id,
        provider: 'mail-provider',
        actionType: AgentExternalActionType.emailSend,
        targetSummary: '1 reviewed recipient',
        riskLevel: AgentExternalActionRiskLevel.high,
        sanitizedPayloadSummary: 'Send reviewed email summary',
        expiresAt: now.add(const Duration(minutes: 5)),
        now: now,
      );

      final unconfirmed = await kernel.verifyExternalActionDraft(
        run: run,
        draftId: draft.id,
        confirmationToken: draft.confirmationToken,
        actionType: AgentExternalActionType.emailSend,
        provider: 'mail-provider',
        now: now,
      );
      expect(unconfirmed.allowed, isFalse);
      expect(
        unconfirmed.status,
        AgentExternalActionDraftGuardStatus.notConfirmed,
      );
      final unconfirmedWithBinding = await kernel.verifyExternalActionDraft(
        run: run,
        draftId: draft.id,
        confirmationToken: draft.confirmationToken,
        actionType: AgentExternalActionType.emailSend,
        provider: 'mail-provider',
        requiredOperationBindingHash: 'a' * 64,
        now: now,
      );
      expect(
        unconfirmedWithBinding.status,
        AgentExternalActionDraftGuardStatus.notConfirmed,
      );

      await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: draft.id,
        confirmationToken: draft.confirmationToken,
        now: now,
      );

      final wrongProvider = await kernel.verifyExternalActionDraft(
        run: run,
        draftId: draft.id,
        confirmationToken: draft.confirmationToken,
        actionType: AgentExternalActionType.emailSend,
        provider: 'other-provider',
        now: now,
      );
      final wrongAction = await kernel.verifyExternalActionDraft(
        run: run,
        draftId: draft.id,
        confirmationToken: draft.confirmationToken,
        actionType: AgentExternalActionType.emailProviderDraftCreate,
        provider: 'mail-provider',
        now: now,
      );
      final allowed = await kernel.verifyExternalActionDraft(
        run: run,
        draftId: draft.id,
        confirmationToken: draft.confirmationToken,
        actionType: AgentExternalActionType.emailSend,
        provider: 'mail-provider',
        now: now,
      );

      expect(
        wrongProvider.status,
        AgentExternalActionDraftGuardStatus.providerMismatch,
      );
      expect(
        wrongAction.status,
        AgentExternalActionDraftGuardStatus.actionTypeMismatch,
      );
      expect(allowed.allowed, isTrue);
    },
  );

  test(
    'Drive share execute requires confirmed matching draft and cannot replay',
    () async {
      final driveClient = _FakeDriveWriteClient();
      final driveKernel = AgentCapabilityKernel(
        [
          AgentDraftDriveShareCapability(repository, driveClient),
          AgentExecuteDriveShareCapability(repository, driveClient),
        ],
        runRepository: repository,
        permissionService: permissionService,
      );

      Future<AgentCapabilityResult> draftShare(
        Map<String, dynamic> arguments,
      ) async {
        await _grantDriveWritePermissions(permissionService, run.id);
        return driveKernel.execute(
          _driveCall(run, 'agent_connector_draft_drive_share', arguments),
        );
      }

      Future<AgentCapabilityResult> executeShare(
        Map<String, dynamic> arguments,
      ) async {
        await _grantDriveWritePermissions(permissionService, run.id);
        return driveKernel.execute(
          _driveCall(run, 'agent_connector_execute_drive_share', arguments),
        );
      }

      final args = _driveShareArguments();
      final draftResult = await draftShare(args);
      expect(draftResult.hasError, isFalse);
      expect(driveClient.shareCalls, 0);

      final unconfirmed = await executeShare({
        ...args,
        'draft_id': draftResult.data['draft_id'],
        'confirmation_token': draftResult.data['confirmation_token'],
      });
      expect(unconfirmed.hasError, isTrue);
      expect(unconfirmed.data['error_type'], 'external_action_invalidStatus');
      expect(driveClient.shareCalls, 0);

      await repository.rejectExternalActionDraft(
        runId: run.id,
        draftId: draftResult.data['draft_id']!.toString(),
      );
      final rejected = await executeShare({
        ...args,
        'draft_id': draftResult.data['draft_id'],
        'confirmation_token': draftResult.data['confirmation_token'],
      });
      expect(rejected.hasError, isTrue);
      expect(rejected.data['error_type'], 'external_action_invalidStatus');
      expect(driveClient.shareCalls, 0);

      final expiredDraft = await draftShare(args);
      await repository.expireExternalActionDraft(
        runId: run.id,
        draftId: expiredDraft.data['draft_id']!.toString(),
      );
      final expired = await executeShare({
        ...args,
        'draft_id': expiredDraft.data['draft_id'],
        'confirmation_token': expiredDraft.data['confirmation_token'],
      });
      expect(expired.hasError, isTrue);
      expect(expired.data['error_type'], 'external_action_expired');
      expect(driveClient.shareCalls, 0);

      final mismatchDraft = await draftShare(args);
      await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: mismatchDraft.data['draft_id']!.toString(),
        confirmationToken: mismatchDraft.data['confirmation_token']!.toString(),
      );
      final mismatched = await executeShare({
        ..._driveShareArguments(itemUuid: 'drive-item-2'),
        'draft_id': mismatchDraft.data['draft_id'],
        'confirmation_token': mismatchDraft.data['confirmation_token'],
      });
      expect(mismatched.hasError, isTrue);
      expect(
        mismatched.data['error_type'],
        'external_action_operationBindingMismatch',
      );
      expect(driveClient.shareCalls, 0);

      final confirmedDraft = await draftShare(args);
      await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: confirmedDraft.data['draft_id']!.toString(),
        confirmationToken: confirmedDraft.data['confirmation_token']!
            .toString(),
      );
      final executed = await executeShare({
        ...args,
        'draft_id': confirmedDraft.data['draft_id'],
        'confirmation_token': confirmedDraft.data['confirmation_token'],
      });
      expect(executed.hasError, isFalse);
      expect(executed.data['status'], 'executed');
      expect(driveClient.shareCalls, 1);

      final replay = await executeShare({
        ...args,
        'draft_id': confirmedDraft.data['draft_id'],
        'confirmation_token': confirmedDraft.data['confirmation_token'],
      });
      expect(replay.hasError, isTrue);
      expect(replay.data['error_type'], 'external_action_alreadyExecuted');
      expect(driveClient.shareCalls, 1);

      final steps = await repository.getSteps(run.id);
      final encodedSteps = jsonEncode(
        steps
            .map((step) => {'input': step.inputJson, 'output': step.outputJson})
            .toList(growable: false),
      );
      expect(encodedSteps, isNot(contains('recipient@example.com')));
      expect(encodedSteps, isNot(contains('Drive Report')));
    },
  );

  test(
    'Gmail draft creation waits for confirmation and updates local draft',
    () async {
      final gmailClient = _FakeGmailDraftCreateClient();
      final gmailKernel = AgentCapabilityKernel(
        [
          AgentDraftGmailDraftCreateCapability(
            repository,
            workspaceRepository,
            gmailClient,
          ),
          AgentExecuteGmailDraftCreateCapability(
            repository,
            workspaceRepository,
            gmailClient,
          ),
        ],
        runRepository: repository,
        permissionService: permissionService,
      );
      final artifact = await workspaceRepository.createArtifact(
        run: run,
        fileName: 'email_draft.json',
        content: _emailDraft().toJsonString(),
        mimeType: agentEmailDraftMimeType,
        metadata: _emailDraft().safeMetadata(),
      );
      final args = {
        'account_id': 1,
        'file_id': artifact.syncId ?? artifact.id.toString(),
      };

      await _grantGmailDraftPermissions(permissionService, run.id);
      final draftResult = await gmailKernel.execute(
        _gmailCall(run, 'agent_connector_draft_gmail_draft_create', args),
      );

      expect(draftResult.hasError, isFalse);
      expect(draftResult.data['status'], 'pending_confirmation');
      expect(draftResult.data['provider'], 'gmail');
      expect(gmailClient.createCalls, 0);

      await _grantGmailDraftPermissions(permissionService, run.id);
      final unconfirmed = await gmailKernel.execute(
        _gmailCall(run, 'agent_connector_execute_gmail_draft_create', {
          ...args,
          'draft_id': draftResult.data['draft_id'],
          'confirmation_token': draftResult.data['confirmation_token'],
        }),
      );
      expect(unconfirmed.hasError, isTrue);
      expect(unconfirmed.data['error_type'], 'external_action_invalidStatus');
      expect(gmailClient.createCalls, 0);
      final pendingAfterRefusal = AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata((await repository.getRun(run.id)).metadata),
      ).pendingRequests;
      expect(pendingAfterRefusal, isEmpty);
      final approvedScopes = AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata((await repository.getRun(run.id)).metadata),
      ).scopedGrants;

      final staleDraftResult = await _draftGmailAction(
        gmailKernel,
        permissionService,
        run,
        args,
      );
      await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: staleDraftResult.data['draft_id']!.toString(),
        confirmationToken: staleDraftResult.data['confirmation_token']!
            .toString(),
      );
      await workspaceRepository.updateArtifactContent(
        runId: run.id,
        fileId: artifact.id,
        content: _emailDraft(body: 'Private body changed').toJsonString(),
        mimeType: agentEmailDraftMimeType,
        metadata: _emailDraft(body: 'Private body changed').safeMetadata(),
      );
      await _grantGmailDraftPermissions(permissionService, run.id);
      final changedCall =
          _gmailCall(run, 'agent_connector_execute_gmail_draft_create', {
            ...args,
            'draft_id': staleDraftResult.data['draft_id'],
            'confirmation_token': staleDraftResult.data['confirmation_token'],
          });
      final changedBytes = await gmailKernel.execute(changedCall);
      expect(changedBytes.hasError, isTrue);
      expect(gmailClient.createCalls, 0);
      final changedPending = AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata((await repository.getRun(run.id)).metadata),
      ).pendingRequests.last;
      expect(changedPending.scope, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(
        approvedScopes.any((grant) => grant.contains(changedPending.scope!)),
        isFalse,
      );
      final staleExecute = await _executeAfterEgressApproval(
        gmailKernel,
        repository,
        permissionService,
        changedCall,
      );
      expect(staleExecute.hasError, isTrue);
      expect(
        staleExecute.data['error_type'],
        'external_action_operationBindingMismatch',
      );
      expect(gmailClient.createCalls, 0);

      await workspaceRepository.updateArtifactContent(
        runId: run.id,
        fileId: artifact.id,
        content: _emailDraft().toJsonString(),
        mimeType: agentEmailDraftMimeType,
        metadata: _emailDraft().safeMetadata(),
      );
      final confirmedDraft = await _draftGmailAction(
        gmailKernel,
        permissionService,
        run,
        args,
      );
      await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: confirmedDraft.data['draft_id']!.toString(),
        confirmationToken: confirmedDraft.data['confirmation_token']!
            .toString(),
      );
      await _grantGmailDraftPermissions(permissionService, run.id);
      final executed = await _executeAfterEgressApproval(
        gmailKernel,
        repository,
        permissionService,
        _gmailCall(run, 'agent_connector_execute_gmail_draft_create', {
          ...args,
          'draft_id': confirmedDraft.data['draft_id'],
          'confirmation_token': confirmedDraft.data['confirmation_token'],
        }),
      );

      expect(executed.hasError, isFalse);
      expect(executed.data['status'], 'executed');
      expect(gmailClient.createCalls, 1);

      final stored = await workspaceRepository.getFile(
        runId: run.id,
        fileId: artifact.id,
      );
      final storedDraft = AgentEmailDraft.fromJson(stored!.extractedText);
      expect(storedDraft.status, AgentEmailDraftStatus.providerDraftCreated);

      final steps = await repository.getSteps(run.id);
      final encodedSteps = jsonEncode(
        steps
            .map((step) => {'input': step.inputJson, 'output': step.outputJson})
            .toList(growable: false),
      );
      expect(encodedSteps, isNot(contains('recipient@example.com')));
      expect(encodedSteps, isNot(contains('Private Subject')));
      expect(encodedSteps, isNot(contains('Private body')));
      expect(encodedSteps, isNot(contains('provider-draft-1')));
    },
  );

  test('Gmail send waits for confirmation and rejects stale drafts', () async {
    final gmailSendClient = _FakeGmailSendClient();
    final gmailKernel = AgentCapabilityKernel(
      [
        AgentDraftGmailSendCapability(
          repository,
          workspaceRepository,
          gmailSendClient,
        ),
        AgentExecuteGmailSendCapability(
          repository,
          workspaceRepository,
          gmailSendClient,
        ),
      ],
      runRepository: repository,
      permissionService: permissionService,
    );
    final artifact = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'email_draft.json',
      content: _emailDraft().toJsonString(),
      mimeType: agentEmailDraftMimeType,
      metadata: _emailDraft().safeMetadata(),
    );
    final args = {
      'account_id': 1,
      'file_id': artifact.syncId ?? artifact.id.toString(),
    };

    await _grantGmailDraftPermissions(permissionService, run.id);
    final draftResult = await gmailKernel.execute(
      _gmailCall(run, 'agent_connector_draft_gmail_send', args),
    );

    expect(draftResult.hasError, isFalse);
    expect(draftResult.data['status'], 'pending_confirmation');
    expect(draftResult.data['provider'], 'gmail');
    expect(draftResult.data['action_type'], 'email_send');
    expect(gmailSendClient.sendCalls, 0);

    await _grantGmailDraftPermissions(permissionService, run.id);
    final unconfirmed = await _executeAfterEgressApproval(
      gmailKernel,
      repository,
      permissionService,
      _gmailCall(run, 'agent_connector_execute_gmail_send', {
        ...args,
        'draft_id': draftResult.data['draft_id'],
        'confirmation_token': draftResult.data['confirmation_token'],
      }),
    );
    expect(unconfirmed.hasError, isTrue);
    expect(unconfirmed.data['error_type'], 'external_action_invalidStatus');
    expect(gmailSendClient.sendCalls, 0);

    final staleDraftResult = await _draftGmailSendAction(
      gmailKernel,
      permissionService,
      run,
      args,
    );
    await repository.confirmExternalActionDraft(
      runId: run.id,
      draftId: staleDraftResult.data['draft_id']!.toString(),
      confirmationToken: staleDraftResult.data['confirmation_token']!
          .toString(),
    );
    await workspaceRepository.updateArtifactContent(
      runId: run.id,
      fileId: artifact.id,
      content: _emailDraft(body: 'Private body changed').toJsonString(),
      mimeType: agentEmailDraftMimeType,
      metadata: _emailDraft(body: 'Private body changed').safeMetadata(),
    );
    await _grantGmailDraftPermissions(permissionService, run.id);
    final staleExecute = await _executeAfterEgressApproval(
      gmailKernel,
      repository,
      permissionService,
      _gmailCall(run, 'agent_connector_execute_gmail_send', {
        ...args,
        'draft_id': staleDraftResult.data['draft_id'],
        'confirmation_token': staleDraftResult.data['confirmation_token'],
      }),
    );
    expect(staleExecute.hasError, isTrue);
    expect(
      staleExecute.data['error_type'],
      'external_action_operationBindingMismatch',
    );
    expect(gmailSendClient.sendCalls, 0);

    await workspaceRepository.updateArtifactContent(
      runId: run.id,
      fileId: artifact.id,
      content: _emailDraft().toJsonString(),
      mimeType: agentEmailDraftMimeType,
      metadata: _emailDraft().safeMetadata(),
    );
    final confirmedDraft = await _draftGmailSendAction(
      gmailKernel,
      permissionService,
      run,
      args,
    );
    await repository.confirmExternalActionDraft(
      runId: run.id,
      draftId: confirmedDraft.data['draft_id']!.toString(),
      confirmationToken: confirmedDraft.data['confirmation_token']!.toString(),
    );
    await _grantGmailDraftPermissions(permissionService, run.id);
    final executed = await _executeAfterEgressApproval(
      gmailKernel,
      repository,
      permissionService,
      _gmailCall(run, 'agent_connector_execute_gmail_send', {
        ...args,
        'draft_id': confirmedDraft.data['draft_id'],
        'confirmation_token': confirmedDraft.data['confirmation_token'],
      }),
    );

    expect(executed.hasError, isFalse);
    expect(executed.data['status'], 'executed');
    expect(executed.data['draft_status'], AgentEmailDraftStatus.sent.jsonName);
    expect(gmailSendClient.sendCalls, 1);

    final replay = await _executeAfterEgressApproval(
      gmailKernel,
      repository,
      permissionService,
      _gmailCall(run, 'agent_connector_execute_gmail_send', {
        ...args,
        'draft_id': confirmedDraft.data['draft_id'],
        'confirmation_token': confirmedDraft.data['confirmation_token'],
      }),
    );
    expect(replay.hasError, isTrue);
    expect(replay.data['error_type'], 'invalid_payload');
    expect(gmailSendClient.sendCalls, 1);

    final stored = await workspaceRepository.getFile(
      runId: run.id,
      fileId: artifact.id,
    );
    final storedDraft = AgentEmailDraft.fromJson(stored!.extractedText);
    expect(storedDraft.status, AgentEmailDraftStatus.sent);

    final steps = await repository.getSteps(run.id);
    final encodedSteps = jsonEncode(
      steps
          .map((step) => {'input': step.inputJson, 'output': step.outputJson})
          .toList(growable: false),
    );
    expect(encodedSteps, isNot(contains('recipient@example.com')));
    expect(encodedSteps, isNot(contains('Private Subject')));
    expect(encodedSteps, isNot(contains('Private body')));
    expect(encodedSteps, isNot(contains('provider-message-1')));
  });

  test('Calendar create update and delete wait for confirmed drafts', () async {
    final calendarClient = _FakeCalendarWriteClient();
    final calendarKernel = AgentCapabilityKernel(
      [
        AgentDraftCalendarEventCreateCapability(
          repository,
          workspaceRepository,
          metadataRepository,
        ),
        AgentExecuteCalendarEventCreateCapability(
          repository,
          workspaceRepository,
          metadataRepository,
          calendarClient,
        ),
        AgentDraftCalendarEventUpdateCapability(
          repository,
          workspaceRepository,
          metadataRepository,
        ),
        AgentExecuteCalendarEventUpdateCapability(
          repository,
          workspaceRepository,
          metadataRepository,
          calendarClient,
        ),
        AgentDraftCalendarEventDeleteCapability(repository, metadataRepository),
        AgentExecuteCalendarEventDeleteCapability(
          repository,
          metadataRepository,
          calendarClient,
        ),
      ],
      runRepository: repository,
      permissionService: permissionService,
    );
    final account = await _seedCalendarAccount(
      metadataRepository,
      grantedScopes: const [],
    );
    final event = await _seedCalendarEvent(metadataRepository, account);
    final artifact = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'calendar_event.json',
      content: _calendarDraft().toJsonString(),
      mimeType: agentCalendarEventDraftMimeType,
      metadata: _calendarDraft().safeMetadata(),
    );
    final createArgs = {
      'account_id': account.id,
      'file_id': artifact.syncId ?? artifact.id.toString(),
    };
    final updateArgs = {...createArgs, 'event_item_uuid': event.itemUuid};
    final deleteArgs = {
      'account_id': account.id,
      'event_item_uuid': event.itemUuid,
    };

    await _grantCalendarArtifactPermissions(permissionService, run.id);
    final createDraft = await calendarKernel.execute(
      _calendarCall(
        run,
        'agent_connector_draft_calendar_event_create',
        createArgs,
      ),
    );
    expect(createDraft.hasError, isFalse);
    expect(createDraft.data['status'], 'pending_confirmation');
    expect(createDraft.data['action_type'], 'calendar_create');
    expect(calendarClient.createCalls, 0);

    await _grantCalendarArtifactPermissions(permissionService, run.id);
    final unconfirmedCreate = await _executeAfterEgressApproval(
      calendarKernel,
      repository,
      permissionService,
      _calendarCall(run, 'agent_connector_execute_calendar_event_create', {
        ...createArgs,
        'draft_id': createDraft.data['draft_id'],
        'confirmation_token': createDraft.data['confirmation_token'],
      }),
    );
    expect(unconfirmedCreate.hasError, isTrue);
    expect(
      unconfirmedCreate.data['error_type'],
      'external_action_invalidStatus',
    );
    expect(calendarClient.createCalls, 0);

    final staleCreate = await _draftCalendarCreateAction(
      calendarKernel,
      permissionService,
      run,
      createArgs,
    );
    await repository.confirmExternalActionDraft(
      runId: run.id,
      draftId: staleCreate.data['draft_id']!.toString(),
      confirmationToken: staleCreate.data['confirmation_token']!.toString(),
    );
    await workspaceRepository.updateArtifactContent(
      runId: run.id,
      fileId: artifact.id,
      content: _calendarDraft(title: 'Changed private title').toJsonString(),
      mimeType: agentCalendarEventDraftMimeType,
      metadata: _calendarDraft(title: 'Changed private title').safeMetadata(),
    );
    await _grantCalendarArtifactPermissions(permissionService, run.id);
    final staleExecute = await _executeAfterEgressApproval(
      calendarKernel,
      repository,
      permissionService,
      _calendarCall(run, 'agent_connector_execute_calendar_event_create', {
        ...createArgs,
        'draft_id': staleCreate.data['draft_id'],
        'confirmation_token': staleCreate.data['confirmation_token'],
      }),
    );
    expect(staleExecute.hasError, isTrue);
    expect(
      staleExecute.data['error_type'],
      'external_action_operationBindingMismatch',
    );
    expect(calendarClient.createCalls, 0);

    await workspaceRepository.updateArtifactContent(
      runId: run.id,
      fileId: artifact.id,
      content: _calendarDraft().toJsonString(),
      mimeType: agentCalendarEventDraftMimeType,
      metadata: _calendarDraft().safeMetadata(),
    );
    final confirmedCreate = await _draftCalendarCreateAction(
      calendarKernel,
      permissionService,
      run,
      createArgs,
    );
    await repository.confirmExternalActionDraft(
      runId: run.id,
      draftId: confirmedCreate.data['draft_id']!.toString(),
      confirmationToken: confirmedCreate.data['confirmation_token']!.toString(),
    );
    await _grantCalendarArtifactPermissions(permissionService, run.id);
    final created = await _executeAfterEgressApproval(
      calendarKernel,
      repository,
      permissionService,
      _calendarCall(run, 'agent_connector_execute_calendar_event_create', {
        ...createArgs,
        'draft_id': confirmedCreate.data['draft_id'],
        'confirmation_token': confirmedCreate.data['confirmation_token'],
      }),
    );
    expect(created.hasError, isFalse);
    expect(created.data['status'], 'executed');
    expect(calendarClient.createCalls, 1);

    await workspaceRepository.updateArtifactContent(
      runId: run.id,
      fileId: artifact.id,
      content: _calendarDraft().toJsonString(),
      mimeType: agentCalendarEventDraftMimeType,
      metadata: _calendarDraft().safeMetadata(),
    );
    final updateDraft = await _draftCalendarUpdateAction(
      calendarKernel,
      permissionService,
      run,
      updateArgs,
    );
    await _grantCalendarArtifactPermissions(permissionService, run.id);
    final unconfirmedUpdate = await _executeAfterEgressApproval(
      calendarKernel,
      repository,
      permissionService,
      _calendarCall(run, 'agent_connector_execute_calendar_event_update', {
        ...updateArgs,
        'draft_id': updateDraft.data['draft_id'],
        'confirmation_token': updateDraft.data['confirmation_token'],
      }),
    );
    expect(unconfirmedUpdate.hasError, isTrue);
    expect(
      unconfirmedUpdate.data['error_type'],
      'external_action_invalidStatus',
    );
    expect(calendarClient.updateCalls, 0);

    await repository.confirmExternalActionDraft(
      runId: run.id,
      draftId: updateDraft.data['draft_id']!.toString(),
      confirmationToken: updateDraft.data['confirmation_token']!.toString(),
    );
    await _grantCalendarArtifactPermissions(permissionService, run.id);
    final updated = await _executeAfterEgressApproval(
      calendarKernel,
      repository,
      permissionService,
      _calendarCall(run, 'agent_connector_execute_calendar_event_update', {
        ...updateArgs,
        'draft_id': updateDraft.data['draft_id'],
        'confirmation_token': updateDraft.data['confirmation_token'],
      }),
    );
    expect(updated.hasError, isFalse);
    expect(updated.data['status'], 'executed');
    expect(calendarClient.updateCalls, 1);

    await _grantCalendarMetadataWritePermissions(permissionService, run.id);
    final deleteDraft = await calendarKernel.execute(
      _calendarCall(
        run,
        'agent_connector_draft_calendar_event_delete',
        deleteArgs,
      ),
    );
    expect(deleteDraft.hasError, isFalse);
    expect(deleteDraft.data['action_type'], 'calendar_delete');
    expect(calendarClient.deleteCalls, 0);

    await _grantCalendarMetadataWritePermissions(permissionService, run.id);
    final unconfirmedDelete = await _executeAfterEgressApproval(
      calendarKernel,
      repository,
      permissionService,
      _calendarCall(run, 'agent_connector_execute_calendar_event_delete', {
        ...deleteArgs,
        'draft_id': deleteDraft.data['draft_id'],
        'confirmation_token': deleteDraft.data['confirmation_token'],
      }),
    );
    expect(unconfirmedDelete.hasError, isTrue);
    expect(
      unconfirmedDelete.data['error_type'],
      'external_action_invalidStatus',
    );
    expect(calendarClient.deleteCalls, 0);

    await repository.confirmExternalActionDraft(
      runId: run.id,
      draftId: deleteDraft.data['draft_id']!.toString(),
      confirmationToken: deleteDraft.data['confirmation_token']!.toString(),
    );
    await _grantCalendarMetadataWritePermissions(permissionService, run.id);
    final deleted = await _executeAfterEgressApproval(
      calendarKernel,
      repository,
      permissionService,
      _calendarCall(run, 'agent_connector_execute_calendar_event_delete', {
        ...deleteArgs,
        'draft_id': deleteDraft.data['draft_id'],
        'confirmation_token': deleteDraft.data['confirmation_token'],
      }),
    );
    expect(deleted.hasError, isFalse);
    expect(deleted.data['status'], 'executed');
    expect(calendarClient.deleteCalls, 1);

    final replayDelete = await _executeAfterEgressApproval(
      calendarKernel,
      repository,
      permissionService,
      _calendarCall(run, 'agent_connector_execute_calendar_event_delete', {
        ...deleteArgs,
        'draft_id': deleteDraft.data['draft_id'],
        'confirmation_token': deleteDraft.data['confirmation_token'],
      }),
    );
    expect(replayDelete.hasError, isTrue);
    expect(replayDelete.data['error_type'], 'external_action_alreadyExecuted');
    expect(calendarClient.deleteCalls, 1);

    final steps = await repository.getSteps(run.id);
    final encodedSteps = jsonEncode(
      steps
          .map((step) => {'input': step.inputJson, 'output': step.outputJson})
          .toList(growable: false),
    );
    expect(encodedSteps, isNot(contains('attendee@example.com')));
    expect(encodedSteps, isNot(contains('Private planning review')));
    expect(encodedSteps, isNot(contains('Private agenda')));
    expect(encodedSteps, isNot(contains('Room 42')));
    expect(encodedSteps, isNot(contains('provider-event-1')));
    expect(encodedSteps, isNot(contains('calendar-primary')));
  });

  for (final sends in [true, false]) {
    group('${sends ? 'Gmail send' : 'Gmail draft create'} failing after the '
        'claim', () {
      late _FakeGmailSendClient sendClient;
      late _FakeGmailDraftCreateClient createClient;
      late AgentCapabilityKernel gmailKernel;
      late AgentCapabilityResult draft;
      late Map<String, Object?> args;

      int providerCalls() => sendClient.sendCalls + createClient.createCalls;

      AgentCapabilityKernel kernelFor(
        AgentRunRepository runs,
        AgentPermissionService permissions,
      ) {
        return AgentCapabilityKernel(
          [
            AgentDraftGmailSendCapability(
              runs,
              workspaceRepository,
              sendClient,
            ),
            AgentExecuteGmailSendCapability(
              runs,
              workspaceRepository,
              sendClient,
            ),
            AgentDraftGmailDraftCreateCapability(
              runs,
              workspaceRepository,
              createClient,
            ),
            AgentExecuteGmailDraftCreateCapability(
              runs,
              workspaceRepository,
              createClient,
            ),
          ],
          runRepository: runs,
          permissionService: permissions,
        );
      }

      AgentCapabilityCall executeCall({bool Function()? isCancelled}) {
        final name = sends
            ? 'agent_connector_execute_gmail_send'
            : 'agent_connector_execute_gmail_draft_create';
        return AgentCapabilityCall(
          run: run,
          name: name,
          arguments: {
            ...args,
            'draft_id': draft.data['draft_id'],
            'confirmation_token': draft.data['confirmation_token'],
          },
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: {name},
          ),
          modelId: 'test-model',
          isCancelled: isCancelled,
        );
      }

      Future<AgentCapabilityResult> execute({
        bool Function()? isCancelled,
      }) async {
        await _grantGmailDraftPermissions(permissionService, run.id);
        return _executeAfterEgressApproval(
          gmailKernel,
          repository,
          permissionService,
          executeCall(isCancelled: isCancelled),
        );
      }

      Future<String?> storedStatus() async {
        final state = AgentExternalActionDraftState.fromRunMetadata(
          repository.decodeMetadata((await repository.getRun(run.id)).metadata),
        );
        return state
            .draftById(draft.data['draft_id']!.toString())
            ?.status
            .jsonName;
      }

      // Checks the encoded text the model reads, not only the kernel result.
      Map<String, dynamic> expectModelToldToCheckProvider(
        AgentCapabilityResult result, {
        bool saved = false,
        String? errorCode = 'storage_failed',
      }) {
        final outcome = ToolExecutionOutcome.fromKernel(
          KernelInvocationResult(
            kernelName: executeCall().name,
            result: result,
            purity: AgentCapabilityPurity.sideEffecting,
            dispatched: true,
          ),
        );
        expect(outcome.outcome, SessionToolOutcome.unknown);
        expect(outcome.effect, SessionEffect.unknown);
        final text = outcome.content.toLowerCase();
        expect(text, isNot(contains('try again')));
        expect(text, isNot(contains('retry')));
        final data = jsonDecode(outcome.content) as Map<String, dynamic>;
        const advice = 'Check the provider before preparing it again.';
        expect(data['hint'], advice);
        expect(data['error'], contains(advice));
        expect(text.contains('could not be saved'), !saved);
        expect(data['error_code'], errorCode);
        expect(data['outcome_unknown'], isTrue);
        return data;
      }

      // Everything in memory is rebuilt, so only the stored run can refuse.
      Future<void> reloadStoredRun() async {
        repository = AgentRunRepository(db);
        permissionService = AgentPermissionService(repository);
        gmailKernel = kernelFor(repository, permissionService);
        run = await repository.getRun(run.id);
      }

      setUp(() async {
        sendClient = _FakeGmailSendClient()
          ..failure = GmailSendResult.failed(
            GmailSendErrorType.transientNetwork,
          );
        createClient = _FakeGmailDraftCreateClient()
          ..failure = GmailDraftCreateResult.failed(
            GmailDraftCreateErrorType.transientNetwork,
          );
        gmailKernel = kernelFor(repository, permissionService);
        final artifact = await workspaceRepository.createArtifact(
          run: run,
          fileName: 'email_draft.json',
          content: _emailDraft().toJsonString(),
          mimeType: agentEmailDraftMimeType,
          metadata: _emailDraft().safeMetadata(),
        );
        args = {
          'account_id': 1,
          'file_id': artifact.syncId ?? artifact.id.toString(),
        };
        draft = await (sends ? _draftGmailSendAction : _draftGmailAction)(
          gmailKernel,
          permissionService,
          run,
          args,
        );
        await repository.confirmExternalActionDraft(
          runId: run.id,
          draftId: draft.data['draft_id']!.toString(),
          confirmationToken: draft.data['confirmation_token']!.toString(),
        );
      });

      test('ends outcome unknown and never runs again', () async {
        final guardEvents = <Map<String, Object?>>[];
        AppLogger.instance.installBreadcrumbSink((
          event, {
          category,
          type,
          data,
        }) {
          if (event == 'agent.external_action_guard.observed') {
            guardEvents.add(Map.of(data!));
          }
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);

        final failed = await execute();

        expect(await storedStatus(), 'outcome_unknown');
        expect(providerCalls(), 1);
        expect(failed.hasError, isTrue);
        expect(failed.data['status'], 'failed');
        expect(failed.data['error_type'], 'transient_network');
        expect(failed.unknownEffect, isTrue);
        expect(failed.errorOrigin, 'kernel.result');
        final told = expectModelToldToCheckProvider(
          failed,
          saved: true,
          errorCode: null,
        );
        expect(told['status'], 'failed');
        expect(told['error_type'], 'transient_network');
        expect(told['failure_category'], 'network');
        // Exact fields: no draft id, token, recipient or content.
        expect(
          guardEvents.where((fields) => fields['state'] == 'outcome_unknown'),
          [
            {
              'runId': run.id.toString(),
              'action': sends ? 'email_send' : 'email_provider_draft_create',
              'state': 'outcome_unknown',
              'reason': 'transient_network',
              'errorCode': 'outcome_unknown',
            },
          ],
        );

        final replay = await execute();
        expect(replay.error, contains('External action result is unknown.'));
        await reloadStoredRun();
        final reloaded = await execute();
        expect(reloaded.error, contains('External action result is unknown.'));
        expect(providerCalls(), 1);
        expect(await storedStatus(), 'outcome_unknown');
      });

      test('still cancels, and ends outcome unknown', () async {
        await expectLater(
          execute(isCancelled: () => providerCalls() > 0),
          throwsA(isA<AgentCapabilityCancelledException>()),
        );
        expect(providerCalls(), 1);
        expect(await storedStatus(), 'outcome_unknown');
      });

      Future<void> refuseOutcomeUnknownWrites() => db.customStatement('''
          CREATE TRIGGER refuse_outcome_unknown BEFORE UPDATE ON agent_runs
          WHEN instr(NEW.metadata, '"status":"outcome_unknown"') > 0
          BEGIN SELECT RAISE(ABORT, 'refused by test'); END
        ''');

      test('ends outcome unknown when the client throws', () async {
        sendClient.thrown = createClient.thrown = _unreadableDatabase;

        final failed = await execute();

        expect(
          failed.errorOrigin,
          'kernel.executor.storage.sqlite_cannot_open',
        );
        expect(failed.unknownEffect, isTrue);
        final told = expectModelToldToCheckProvider(failed, saved: true);
        expect(told['error_type'], 'storage_failed');
        expect(await storedStatus(), 'outcome_unknown');

        await reloadStoredRun();
        final replay = await execute();
        expect(replay.error, contains('External action result is unknown.'));
        expect(providerCalls(), 1);
      });

      test('a failed status write never hides what the client threw', () async {
        await refuseOutcomeUnknownWrites();
        sendClient.thrown = createClient.thrown = _unreadableDatabase;
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final failed = await execute();

        expect(failed.data['error_code'], 'storage_failed');
        expect(
          failed.errorOrigin,
          'kernel.executor.storage.sqlite_cannot_open',
        );
        expect(failed.errorCause, contains('unable to open database file'));
        expect(failed.unknownEffect, isTrue);
        final told = expectModelToldToCheckProvider(failed);
        expect(told['error_type'], 'storage_failed');
        expect(
          lines.where(
            (line) =>
                line.contains('event=agent.external_action_guard.observed') &&
                line.contains('state=unchanged') &&
                line.contains('errorCode=storage_failed'),
          ),
          hasLength(1),
        );
        expect(await storedStatus(), 'executing');

        await reloadStoredRun();
        final replay = await execute();
        expect(
          replay.error,
          contains('External action execution is already in progress.'),
        );
        expect(providerCalls(), 1);
      });

      for (final saved in [true, false]) {
        test('still cancels when the client throws and the status write '
            '${saved ? 'succeeds' : 'fails'}', () async {
          if (!saved) await refuseOutcomeUnknownWrites();
          sendClient.thrown = createClient.thrown = _unreadableDatabase;

          await expectLater(
            execute(isCancelled: () => providerCalls() > 0),
            throwsA(isA<AgentCapabilityCancelledException>()),
          );
          expect(providerCalls(), 1);
          expect(await storedStatus(), saved ? 'outcome_unknown' : 'executing');
        });
      }

      test('still cancels when the status write fails', () async {
        await refuseOutcomeUnknownWrites();

        await expectLater(
          execute(isCancelled: () => providerCalls() > 0),
          throwsA(isA<AgentCapabilityCancelledException>()),
        );
        expect(await storedStatus(), 'executing');
      });

      test('shows a failed status write and keeps the approval used', () async {
        await refuseOutcomeUnknownWrites();

        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final failed = await execute();

        expect(failed.unknownEffect, isTrue);
        final told = expectModelToldToCheckProvider(failed);
        expect(told['error_type'], 'transient_network');
        expect(told['failure_category'], 'network');
        expect(
          lines.where(
            (line) =>
                line.contains('event=agent.capability_execution.failed') &&
                line.contains('errorCode=storage_failed'),
          ),
          hasLength(1),
        );
        expect(
          lines.where(
            (line) =>
                line.contains('event=agent.external_action_guard.observed') &&
                line.contains('state=unchanged') &&
                line.contains('errorCode=storage_failed'),
          ),
          hasLength(1),
        );
        expect(providerCalls(), 1);
        expect(await storedStatus(), 'executing');

        await db.customStatement('DROP TRIGGER refuse_outcome_unknown');
        await reloadStoredRun();
        final replay = await execute();
        expect(
          replay.error,
          contains('External action execution is already in progress.'),
        );
        expect(providerCalls(), 1);
      });

      // The second audit write, made after the first one fails, records
      // storage_failed. So this refuses either the first write or both.
      for (final (label, refused, saved) in [
        ('first audit write also fails', "'%transient_network%'", false),
        ('whole step audit also fails', "'%'", false),
        (
          'status is saved but the first audit write fails',
          "'%transient_network%'",
          true,
        ),
        ('status is saved but the whole step audit fails', "'%'", true),
      ]) {
        test('keeps the unknown result when the $label', () async {
          if (!saved) await refuseOutcomeUnknownWrites();
          await db.customStatement('''
            CREATE TRIGGER refuse_step_result BEFORE UPDATE ON agent_run_steps
            WHEN NEW.status = 'failed' AND NEW.output_json LIKE $refused
            BEGIN SELECT RAISE(ABORT, 'refused by test'); END
          ''');

          final failed = await execute();

          expect(failed.unknownEffect, isTrue);
          final told = expectModelToldToCheckProvider(
            failed,
            saved: saved,
            errorCode: saved ? null : 'storage_failed',
          );
          expect(told['error_type'], 'transient_network');
          expect(told['failure_category'], 'network');
          expect(providerCalls(), 1);
          expect(await storedStatus(), saved ? 'outcome_unknown' : 'executing');
        });
      }
    });
  }
}

final _unreadableDatabase = SqliteException(
  message: 'unable to open database file',
  extendedResultCode: 14,
);

AgentCapabilityCall _call(AgentRun run) {
  return AgentCapabilityCall(
    run: run,
    name: 'agent_test_capability',
    arguments: {
      'query': 'private search text',
      'url': 'https://example.com/path?token=secret-token',
    },
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {'agent_test_capability'},
    ),
    modelId: 'test-model',
  );
}

AgentCapabilityCall _driveCall(
  AgentRun run,
  String name,
  Map<String, dynamic> arguments,
) {
  return AgentCapabilityCall(
    run: run,
    name: name,
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: {name},
    ),
    modelId: 'test-model',
  );
}

AgentCapabilityCall _gmailCall(
  AgentRun run,
  String name,
  Map<String, dynamic> arguments,
) {
  return AgentCapabilityCall(
    run: run,
    name: name,
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: {name},
    ),
    modelId: 'test-model',
  );
}

AgentCapabilityCall _calendarCall(
  AgentRun run,
  String name,
  Map<String, dynamic> arguments,
) {
  return AgentCapabilityCall(
    run: run,
    name: name,
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: {name},
    ),
    modelId: 'test-model',
  );
}

Map<String, dynamic> _driveShareArguments({String itemUuid = 'drive-item-1'}) {
  return {
    'account_id': 1,
    'item_uuid': itemUuid,
    'share_type': 'user',
    'role': 'reader',
    'recipient_email': 'recipient@example.com',
    'send_notification_email': false,
  };
}

AgentEmailDraft _emailDraft({String body = 'Private body'}) {
  return AgentEmailDraft(
    to: const ['recipient@example.com'],
    subject: 'Private Subject',
    body: body,
    status: AgentEmailDraftStatus.ready,
  );
}

AgentCalendarEventDraft _calendarDraft({
  String title = 'Private planning review',
}) {
  return AgentCalendarEventDraft(
    title: title,
    startTime: '2026-06-25T09:00:00+02:00',
    endTime: '2026-06-25T09:30:00+02:00',
    timeZone: 'Europe/Warsaw',
    location: 'Room 42',
    attendees: const ['attendee@example.com'],
    description: 'Private agenda',
    calendarTargetAlias: googleCalendarIdAlias('calendar-primary'),
    status: AgentCalendarEventDraftStatus.ready,
  );
}

Future<void> _grantDriveWritePermissions(
  AgentPermissionService permissionService,
  int runId,
) async {
  await permissionService.allowOnceForRun(
    runId: runId,
    category: AgentPermissionCategory.connectorMetadataRead,
  );
  await permissionService.allowOnceForRun(
    runId: runId,
    category: AgentPermissionCategory.connectorExternalWrite,
  );
}

Future<AgentCapabilityResult> _executeAfterEgressApproval(
  AgentCapabilityKernel kernel,
  AgentRunRepository repository,
  AgentPermissionService permissionService,
  AgentCapabilityCall call,
) async {
  final first = await kernel.execute(call);
  final state = AgentPermissionState.fromRunMetadata(
    repository.decodeMetadata((await repository.getRun(call.run.id)).metadata),
  );
  final pending = state.pendingRequests
      .where((request) => request.capabilityName == call.name)
      .lastOrNull;
  if (pending == null) return first;
  expect(first.hasError, isTrue);
  expect(pending.scope, matches(RegExp(r'^[0-9a-f]{64}$')));
  final approval = await permissionService.allowOnceForRun(
    runId: call.run.id,
    category: pending.category,
    scope: pending.scope,
  );
  expect(approval.applied, isTrue);
  return kernel.execute(call);
}

Future<void> _grantGmailDraftPermissions(
  AgentPermissionService permissionService,
  int runId,
) async {
  await permissionService.allowOnceForRun(
    runId: runId,
    category: AgentPermissionCategory.workspaceContentRead,
  );
  await permissionService.allowOnceForRun(
    runId: runId,
    category: AgentPermissionCategory.connectorMetadataRead,
  );
  await permissionService.allowOnceForRun(
    runId: runId,
    category: AgentPermissionCategory.connectorExternalWrite,
  );
}

Future<void> _grantCalendarArtifactPermissions(
  AgentPermissionService permissionService,
  int runId,
) async {
  await permissionService.allowOnceForRun(
    runId: runId,
    category: AgentPermissionCategory.workspaceContentRead,
  );
  await _grantCalendarMetadataWritePermissions(permissionService, runId);
}

Future<void> _grantCalendarMetadataWritePermissions(
  AgentPermissionService permissionService,
  int runId,
) async {
  await permissionService.allowOnceForRun(
    runId: runId,
    category: AgentPermissionCategory.connectorMetadataRead,
  );
  await permissionService.allowOnceForRun(
    runId: runId,
    category: AgentPermissionCategory.connectorExternalWrite,
  );
}

Future<AgentCapabilityResult> _draftGmailAction(
  AgentCapabilityKernel kernel,
  AgentPermissionService permissionService,
  AgentRun run,
  Map<String, dynamic> arguments,
) async {
  await _grantGmailDraftPermissions(permissionService, run.id);
  return kernel.execute(
    _gmailCall(run, 'agent_connector_draft_gmail_draft_create', arguments),
  );
}

Future<AgentCapabilityResult> _draftGmailSendAction(
  AgentCapabilityKernel kernel,
  AgentPermissionService permissionService,
  AgentRun run,
  Map<String, dynamic> arguments,
) async {
  await _grantGmailDraftPermissions(permissionService, run.id);
  return kernel.execute(
    _gmailCall(run, 'agent_connector_draft_gmail_send', arguments),
  );
}

Future<AgentCapabilityResult> _draftCalendarCreateAction(
  AgentCapabilityKernel kernel,
  AgentPermissionService permissionService,
  AgentRun run,
  Map<String, dynamic> arguments,
) async {
  await _grantCalendarArtifactPermissions(permissionService, run.id);
  return kernel.execute(
    _calendarCall(
      run,
      'agent_connector_draft_calendar_event_create',
      arguments,
    ),
  );
}

Future<AgentCapabilityResult> _draftCalendarUpdateAction(
  AgentCapabilityKernel kernel,
  AgentPermissionService permissionService,
  AgentRun run,
  Map<String, dynamic> arguments,
) async {
  await _grantCalendarArtifactPermissions(permissionService, run.id);
  return kernel.execute(
    _calendarCall(
      run,
      'agent_connector_draft_calendar_event_update',
      arguments,
    ),
  );
}

Future<ConnectorAccount> _seedCalendarAccount(
  ConnectorMetadataRepository repository, {
  List<String> grantedScopes = const [],
}) {
  return repository.upsertAccount(
    provider: ConnectorProviderType.googleCalendar.storageValue,
    providerAccountIdHash: _hash('account', 'calendar-account-1'),
    displayEmail: 'calendar@example.com',
    displayName: 'Calendar Account',
    grantedScopes: grantedScopes,
  );
}

Future<ConnectorItem> _seedCalendarEvent(
  ConnectorMetadataRepository repository,
  ConnectorAccount account,
) {
  const calendarId = 'calendar-primary';
  return repository.upsertItem(
    itemUuid: 'calendar-event-1',
    accountId: account.id,
    provider: ConnectorProviderType.googleCalendar.storageValue,
    itemType: ConnectorItemKind.event.storageValue,
    providerItemIdHash: _hash('event', 'provider-event-1'),
    providerItemId: 'provider-event-1',
    parentProviderItemId: calendarId,
    parentProviderItemIdHash: _hash('calendar', calendarId),
    title: 'Private planning review',
    snippet: 'Private planning review',
    versionToken: 'calendar-version-1',
    metadata: {
      'calendarIdAlias': googleCalendarIdAlias(calendarId),
      'startTime': '2026-06-25T09:00:00+02:00',
      'endTime': '2026-06-25T09:30:00+02:00',
      'timeZone': 'Europe/Warsaw',
      'attendeeCount': 1,
      'locationSummary': 'Room 42',
    },
  );
}

String _hash(String kind, String value) {
  return sha256.convert(utf8.encode('$kind:$value')).toString();
}

class _RecordingExecutor implements AgentCapabilityExecutor {
  _RecordingExecutor({
    required this.category,
    this.tier = AgentCapabilityTier.agent,
  });

  final AgentPermissionCategory category;
  final AgentCapabilityTier tier;
  int callCount = 0;
  AgentCapabilityCall? lastCall;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: 'agent_test_capability',
    description: 'Test capability.',
    parameters: const {'type': 'object'},
    requiredPermissionCategory: category,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    tier: tier,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    callCount += 1;
    lastCall = call;
    return AgentCapabilityResult.ok({
      'content': 'sensitive result body',
      'url': 'https://example.com/result?token=secret-token',
      'count': 1,
    });
  }
}

class _ArgumentKeyExecutor extends _ResultExecutor {
  _ArgumentKeyExecutor(this.name, this.property)
    : super(AgentCapabilityResult.ok(const {}));

  final String name;
  final String property;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: name,
    description: 'Test argument key logging.',
    parameters: {
      'type': 'object',
      'properties': {
        property: {'type': 'string'},
      },
    },
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
  );
}

class _FailingAuditRepository extends AgentRunRepository {
  _FailingAuditRepository(super.db);
  @override
  Future<void> updateStep({
    required int id,
    AgentRunStepStatus? status,
    String? detail,
    Map<String, dynamic>? output,
    String? errorMessage,
    bool markStarted = false,
    bool markCompleted = false,
  }) async {
    if (markCompleted) {
      throw SqliteException(extendedResultCode: 13, message: 'PRIVATE_SQL');
    }
    return super.updateStep(
      id: id,
      status: status,
      detail: detail,
      output: output,
      errorMessage: errorMessage,
      markStarted: markStarted,
      markCompleted: markCompleted,
    );
  }
}

class _ThrowingExecutor implements AgentCapabilityExecutor {
  _ThrowingExecutor(this.error);

  final Object error;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_test_capability',
    description: 'Test capability.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    tier: AgentCapabilityTier.agent,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    throw error;
  }
}

class _TransientExecutor implements AgentCapabilityExecutor {
  _TransientExecutor(this.purity);

  final AgentCapabilityPurity purity;
  int callCount = 0;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: 'agent_test_capability',
    description: 'Test transient connector.',
    parameters: const {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: purity,
    costClass: AgentCapabilityCostClass.cheap,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    callCount += 1;
    if (callCount == 1) {
      throw DioException(
        requestOptions: RequestOptions(path: '/connector'),
        response: Response(
          requestOptions: RequestOptions(path: '/connector'),
          statusCode: 503,
        ),
      );
    }
    return AgentCapabilityResult.ok({'count': callCount});
  }
}

class _FakeGmailDraftCreateClient implements GmailDraftCreateClient {
  int createCalls = 0;
  GmailDraftCreateResult? failure;
  Exception? thrown;

  @override
  Future<GmailDraftCreateValidationResult> validateCreateDraft(
    GmailDraftCreateRequest request,
  ) async {
    return const GmailDraftCreateValidationResult.ok();
  }

  @override
  Future<GmailDraftCreateResult> createDraft(
    GmailDraftCreateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    createCalls += 1;
    if (thrown != null) throw thrown!;
    if (failure != null) return failure!;
    return GmailDraftCreateResult.ok({
      'status': 'executed',
      'action_type': 'gmail_draft_create',
      'provider': 'gmail',
      'account_id': request.accountId,
      'recipient_count': request.draft.recipientCount,
      'attachment_count': request.draft.attachmentCount,
      'content_char_count': request.draft.body.length,
      'draft_status': AgentEmailDraftStatus.providerDraftCreated.jsonName,
    });
  }
}

class _FakeGmailSendClient implements GmailSendClient {
  int sendCalls = 0;
  GmailSendResult? failure;
  Exception? thrown;

  @override
  Future<GmailSendValidationResult> validateSend(
    GmailSendRequest request,
  ) async {
    return const GmailSendValidationResult.ok();
  }

  @override
  Future<GmailSendResult> send(
    GmailSendRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    sendCalls += 1;
    if (thrown != null) throw thrown!;
    if (failure != null) return failure!;
    return GmailSendResult.ok({
      'status': 'executed',
      'action_type': 'gmail_send',
      'provider': 'gmail',
      'account_id': request.accountId,
      'recipient_count': request.draft.recipientCount,
      'attachment_count': request.draft.attachmentCount,
      'content_char_count': request.draft.body.length,
      'draft_status': AgentEmailDraftStatus.sent.jsonName,
      'provider_message_id_hash': 'safe-provider-message-hash',
    });
  }
}

class _FakeCalendarWriteClient implements CalendarWriteClient {
  int createCalls = 0;
  int updateCalls = 0;
  int deleteCalls = 0;

  @override
  Future<CalendarWriteValidationResult> validateCreate(
    CalendarEventCreateRequest request,
  ) async {
    return const CalendarWriteValidationResult.ok();
  }

  @override
  Future<CalendarWriteResult> createEvent(
    CalendarEventCreateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    createCalls += 1;
    return CalendarWriteResult.ok({
      'status': 'executed',
      'action_type': 'calendar_create',
      'provider': ConnectorProviderType.googleCalendar.storageValue,
      'account_id': request.accountId,
      'event_item_uuid': 'calendar-event-created',
      'calendar_id_alias': request.calendarIdAlias,
      'attendee_count': request.draft.attendeeCount,
      'duration_minutes': request.draft.durationMinutes,
    });
  }

  @override
  Future<CalendarWriteValidationResult> validateUpdate(
    CalendarEventUpdateRequest request,
  ) async {
    return const CalendarWriteValidationResult.ok();
  }

  @override
  Future<CalendarWriteResult> updateEvent(
    CalendarEventUpdateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    updateCalls += 1;
    return CalendarWriteResult.ok({
      'status': 'executed',
      'action_type': 'calendar_update',
      'provider': ConnectorProviderType.googleCalendar.storageValue,
      'account_id': request.accountId,
      'event_item_uuid': request.eventItemUuid,
      'attendee_count': request.draft.attendeeCount,
      'duration_minutes': request.draft.durationMinutes,
    });
  }

  @override
  Future<CalendarWriteValidationResult> validateDelete(
    CalendarEventDeleteRequest request,
  ) async {
    return const CalendarWriteValidationResult.ok();
  }

  @override
  Future<CalendarWriteResult> deleteEvent(
    CalendarEventDeleteRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    deleteCalls += 1;
    return CalendarWriteResult.ok({
      'status': 'executed',
      'action_type': 'calendar_delete',
      'provider': ConnectorProviderType.googleCalendar.storageValue,
      'account_id': request.accountId,
      'event_item_uuid': request.eventItemUuid,
      'attendee_count': 1,
    });
  }
}

class _FakeDriveWriteClient implements DriveWriteClient {
  int shareCalls = 0;

  @override
  Future<DriveWriteValidationResult> validateUpload(
    DriveUploadRequest request,
  ) async {
    return const DriveWriteValidationResult.ok();
  }

  @override
  Future<DriveWriteResult> upload(
    DriveUploadRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    return DriveWriteResult.ok(const {
      'status': 'executed',
      'action_type': 'drive_upload',
    });
  }

  @override
  Future<DriveWriteValidationResult> validateShare(
    DriveShareRequest request,
  ) async {
    return const DriveWriteValidationResult.ok();
  }

  @override
  Future<DriveWriteResult> share(
    DriveShareRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    shareCalls += 1;
    return DriveWriteResult.ok(const {
      'status': 'executed',
      'action_type': 'drive_share',
      'provider': 'google_drive',
      'recipient_count': 1,
    });
  }

  @override
  Future<DriveWriteValidationResult> validateMove(
    DriveMoveRequest request,
  ) async {
    return const DriveWriteValidationResult.ok();
  }

  @override
  Future<DriveWriteResult> move(
    DriveMoveRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    return DriveWriteResult.ok(const {
      'status': 'executed',
      'action_type': 'drive_move',
    });
  }

  @override
  Future<DriveWriteValidationResult> validateDelete(
    DriveDeleteRequest request,
  ) async {
    return const DriveWriteValidationResult.ok();
  }

  @override
  Future<DriveWriteResult> delete(
    DriveDeleteRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    return DriveWriteResult.ok(const {
      'status': 'executed',
      'action_type': 'drive_trash',
    });
  }
}

class _ResultExecutor extends _ThrowingExecutor {
  _ResultExecutor(this.result) : super(StateError('unused'));
  final AgentCapabilityResult result;
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async =>
      result;
}

class _SchemaExecutor extends _ThrowingExecutor {
  _SchemaExecutor() : super(StateError('must not execute'));
  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_test_capability',
    description: 'schema check',
    parameters: {
      'type': 'object',
      'properties': {
        'path': {'type': 'string'},
      },
      'required': ['path'],
    },
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
  );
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

class _GuestIdentity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() => const LocalDataIdentity.guest();
}

class _FaultSink implements AgentToolFaultSink {
  final faults = <AgentToolFault>[];
  @override
  void report(AgentToolFault fault) => faults.add(fault);
}

class _DeliverySentry extends SdkTestSentryService {
  _DeliverySentry(AnalyticsService analytics) : super(analytics: analytics);
  final events = <SentryEvent>[];
  @override
  bool get isActive => true;
  @override
  Future<SentryId> captureEvent(SentryEvent event) async {
    events.add(event);
    return event.eventId;
  }
}
