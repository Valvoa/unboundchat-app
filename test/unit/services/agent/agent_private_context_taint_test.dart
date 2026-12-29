// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:drift/drift.dart' show Value;

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_private_context.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

import '../../../helpers/service_failure_logs.dart';

import '../../../helpers/test_database.dart';

const _key = 'agentPrivateContext';

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

class _Executor implements AgentCapabilityExecutor {
  _Executor(this.categories, {this.fail = false});
  final List<AgentPermissionCategory> categories;
  final bool fail;
  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: 'agent_test_read',
    description: 'Test read',
    parameters: const {'type': 'object'},
    requiredPermissionCategory: categories.first,
    requiredPermissionCategories: categories,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
  );
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async => fail
      ? AgentCapabilityResult.failure('Test failure')
      : AgentCapabilityResult.ok({'value': 'unchanged'});
}

class _WriteFailureRepository extends AgentRunRepository {
  _WriteFailureRepository(super.db);
  @override
  Future<AgentRunMetadataMutationResult> updateActiveRunMetadataWithValidity({
    required int id,
    required Map<String, dynamic>? Function(
      ({Map<String, dynamic> metadata, bool isMalformed}) decoded,
    )
    update,
  }) async => throw StateError('private-context-write-sentinel');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late AgentRunRepository repository;
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('private-context-taint-');
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(root.absolute.path);
    db = createTestDatabase();
    repository = AgentRunRepository(db);
  });
  tearDown(() async {
    await db.close();
    AppDirectories.clearCache();
    root.deleteSync(recursive: true);
  });

  Map<String, dynamic> metadata(AgentRun run) =>
      repository.decodeMetadata(run.metadata);
  Map<String, dynamic> seed(List<String> sources, [int since = 0]) => {
    _key: {'version': 1, 'sources': sources, 'since': since},
  };

  Future<AgentCapabilityResult> execute(
    AgentRun run,
    _Executor executor, {
    AgentRunRepository? writer,
  }) {
    final repo = writer ?? repository;
    return AgentCapabilityKernel(
      [executor],
      runRepository: repo,
      permissionService: AgentPermissionService(repo),
    ).execute(
      AgentCapabilityCall(
        run: run,
        name: executor.definition.name,
        arguments: const {},
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {executor.definition.name},
        ),
      ),
    );
  }

  test(
    'successful read records every private category and execution step',
    () async {
      final run = await repository.createRun(query: 'test', title: 'test');
      await repository.createNextStep(runId: run.id, title: 'Prior step');
      final result = await execute(
        run,
        _Executor([
          AgentPermissionCategory.memoryRead,
          AgentPermissionCategory.connectorContentRead,
          AgentPermissionCategory.workspaceMetadataList,
        ]),
      );
      expect(result.hasError, isFalse);
      final step = (await repository.getSteps(run.id)).last;
      expect(
        metadata(await repository.getRun(run.id))[_key],
        seed(['connectorContent', 'memory'], step.stepIndex)[_key],
      );
    },
  );

  test('failed private read does not taint', () async {
    final run = await repository.createRun(query: 'test', title: 'test');
    final result = await execute(
      run,
      _Executor([AgentPermissionCategory.memoryRead], fail: true),
    );
    expect(result.hasError, isTrue);
    expect(
      metadata(await repository.getRun(run.id)).containsKey(_key),
      isFalse,
    );
  });

  test('non-private capability does not taint', () async {
    final run = await repository.createRun(query: 'test', title: 'test');
    await execute(
      run,
      _Executor([AgentPermissionCategory.workspaceMetadataList]),
    );
    expect(
      metadata(await repository.getRun(run.id)).containsKey(_key),
      isFalse,
    );
  });

  test(
    'taint write failure does not change successful result or step',
    () async {
      final lines = captureServiceFailureLogs();
      final logger = AppLogger.instance;
      final settings = logger.settings;
      logger.updateSettings(const LogSettings(loggingEnabled: false));
      addTearDown(() => logger.updateSettings(settings));
      final run = await repository.createRun(query: 'test', title: 'test');
      final result = await execute(
        run,
        _Executor([AgentPermissionCategory.memoryRead]),
        writer: _WriteFailureRepository(db),
      );
      expect(result.data, {'value': 'unchanged'});
      final step = (await repository.getSteps(run.id)).single;
      expect(step.status, AgentRunStepStatus.completed);
      final events = lines.where(
        (line) => line.contains('event=agent.private_context_write.degraded'),
      );
      expect(events, hasLength(1), reason: lines.join('\n'));
      expect(events.single, contains('errorCode=operation_invalid_state'));
      expect(events.single, contains('errorRuntimeType=StateError'));
      expect(events.single, contains('trigger=capability'));
      expect(events.single, contains('runId=${run.id}'));
      expect(events.single, contains('stepId=${step.id}'));
      expect(
        lines.join('\n'),
        isNot(contains('private-context-write-sentinel')),
      );
    },
  );

  test('persistence and whole-map replacement preserve taint', () async {
    final run = await repository.createRun(query: 'test', title: 'test');
    await execute(run, _Executor([AgentPermissionCategory.memoryRead]));
    final before = metadata(await repository.getRun(run.id))[_key];
    expect(before, seed(['memory'])[_key]);
    await repository.updateRun(id: run.id, metadata: {'replacement': true});
    expect(metadata(await AgentRunRepository(db).getRun(run.id))[_key], before);
  });

  test(
    'taint changes no permissions, tool JSON, result, or step count',
    () async {
      final clean = await repository.createRun(query: 'test', title: 'test');
      final tainted = await repository.createRun(
        query: 'test',
        title: 'test',
        metadata: seed(['history']),
      );
      final executor = _Executor([AgentPermissionCategory.memoryRead]);
      final permissions = AgentPermissionService(repository);
      final a = permissions.check(run: clean, capability: executor.definition);
      final b = permissions.check(
        run: tainted,
        capability: executor.definition,
      );
      expect(
        (a.decision, a.category, a.scope),
        (b.decision, b.category, b.scope),
      );
      final json = jsonEncode(executor.definition.toToolJson());
      final cleanResult = await execute(clean, executor);
      final taintedResult = await execute(tainted, executor);
      expect(jsonEncode(executor.definition.toToolJson()), json);
      expect(cleanResult.data, taintedResult.data);
      expect(await repository.getSteps(clean.id), hasLength(1));
      expect(await repository.getSteps(tainted.id), hasLength(1));
    },
  );

  test(
    'concurrent records union sources and keep the first write step',
    () async {
      final run = await repository.createRun(query: 'test', title: 'test');
      await repository.recordPrivateContextTaint(
        id: run.id,
        sources: {AgentPrivateContextSource.history},
        sinceStepIndex: 2,
      );
      await Future.wait([
        repository.recordPrivateContextTaint(
          id: run.id,
          sources: {AgentPrivateContextSource.memory},
          sinceStepIndex: 3,
        ),
        repository.recordPrivateContextTaint(
          id: run.id,
          sources: {AgentPrivateContextSource.ocr},
          sinceStepIndex: 4,
        ),
      ]);
      expect(
        metadata(await repository.getRun(run.id))[_key],
        seed(['history', 'memory', 'ocr'], 2)[_key],
      );
      await repository.updateRun(id: run.id, metadata: seed(['history'], 9));
      expect(
        metadata(await repository.getRun(run.id))[_key],
        seed(['history', 'memory', 'ocr'], 2)[_key],
      );
    },
  );

  test('terminal runs are unchanged by recording', () async {
    final run = await repository.createRun(query: 'test', title: 'test');
    await repository.updateRun(id: run.id, status: AgentRunStatus.completed);
    final before = await repository.getRun(run.id);
    final after = await repository.recordPrivateContextTaint(
      id: run.id,
      sources: {AgentPrivateContextSource.memory},
      sinceStepIndex: 3,
    );
    expect(after.metadata, before.metadata);
    expect(after.updatedAt, before.updatedAt);
  });

  test(
    'malformed taint fails closed when recording or replacing metadata',
    () async {
      final run = await repository.createRun(
        query: 'test',
        title: 'test',
        metadata: {_key: null},
      );
      await repository.updateRun(id: run.id, metadata: {'replacement': true});
      final before = AgentPrivateContextState.fromRunMetadata(
        metadata(await repository.getRun(run.id)),
      );
      expect(before.sources, AgentPrivateContextSource.values.toSet());
      final after = await repository.recordPrivateContextTaint(
        id: run.id,
        sources: {AgentPrivateContextSource.memory},
        sinceStepIndex: 3,
      );
      final state = AgentPrivateContextState.fromRunMetadata(metadata(after));
      expect(state.sources, AgentPrivateContextSource.values.toSet());
      expect(state.since, 0);
    },
  );

  test(
    'malformed outer JSON stays fail-closed without resetting permissions',
    () async {
      final run = await repository.createRun(query: 'test', title: 'test');
      await (db.update(db.agentRuns)..where((row) => row.id.equals(run.id)))
          .write(const AgentRunsCompanion(metadata: Value('{broken')));
      final before = await repository.getRun(run.id);
      final after = await repository.recordPrivateContextTaint(
        id: run.id,
        sources: {AgentPrivateContextSource.memory},
        sinceStepIndex: 3,
      );
      expect(after.metadata, before.metadata);
      final decoded = repository.decodeMetadataWithValidity(after.metadata);
      final state = AgentPrivateContextState.fromRunMetadata(
        decoded.metadata,
        isMalformed: decoded.isMalformed,
      );
      expect(state.sources, AgentPrivateContextSource.values.toSet());
      expect(state.since, 0);
      final executor = _Executor([AgentPermissionCategory.memoryRead]);
      expect(
        AgentPermissionService(
          repository,
        ).check(run: after, capability: executor.definition).needsConfirmation,
        isTrue,
      );
    },
  );
}
