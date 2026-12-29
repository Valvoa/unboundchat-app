// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/prompts/skills_index.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_tools.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../../helpers/test_database.dart';

class _Model extends Fake implements UnifiedModel {}

class _CommitFailureRepository extends Fake implements SkillRepository {
  _CommitFailureRepository(this.message);
  final String message;
  @override
  Future<SkillRepository> snapshotForScope({int? projectId}) async => this;
  @override
  SkillPackage? getPackage(String name) => null;
  @override
  Future<SkillCommitResult> commit(
    List<SkillMutation> mutations, {
    required SkillActor actor,
    required String reason,
    int? learningJobId,
    int? runId,
  }) async => throw FormatException(message);
}

class _RetrySnapshotRepository extends Fake implements SkillRepository {
  _RetrySnapshotRepository(this.snapshot);
  final SkillRepository snapshot;
  int attempts = 0;
  @override
  Future<SkillRepository> snapshotForScope({int? projectId}) {
    if (++attempts == 1) return Future.error(StateError('PRIVATE_SNAPSHOT'));
    return Future.value(snapshot);
  }
}

void main() {
  late AppDatabase db;
  late AgentRun run;
  late DriftSkillRepository repository;
  late InMemoryRuntimeRunContextRegistry contexts;

  setUp(() async {
    db = createTestDatabase();
    addTearDown(db.close);
    run = await AgentRunRepository(db).createRun(query: '', title: 'test');
    repository = DriftSkillRepository(db);
    contexts = InMemoryRuntimeRunContextRegistry();
  });

  void bind(
    SkillActor actor, {
    bool userRequested = false,
    FrozenPrompt? prompt,
  }) {
    final ledger = SkillReadLedger();
    final now = DateTime.utc(2026);
    contexts.bind(
      run.id,
      RuntimeTurnScope(
        run: run,
        session: AgentSessionRecord(
          id: 1,
          sessionUuid: 'session',
          kind: AgentSessionKind.chat,
          frozenPrompt: prompt,
          compressionCount: 0,
          counters: const SessionNudgeCounters(),
          todos: const [],
          state: const {},
          createdAt: now,
          updatedAt: now,
        ),
        kind: TurnKind.live,
        model: _Model(),
        workspace: const WorkspaceScopeBinding(),
        token: AgentRunCancellationToken(runId: run.id, syncId: 'test'),
        surface: ToolSurface.empty,
        skillLedger: ledger,
        skillViews: SkillReadSession(ledger),
        memoryApplier: MemoryBatchApplier(),
        trustedUrlFetchHosts: const {},
        attended: true,
        skillActor: actor,
        userRequestedSkillEdit: userRequested,
        privateChat: false,
        projectId: null,
        settings: const AgentRuntimeSettings(),
      ),
    );
  }

  Future<AgentCapabilityResult> call(String name, Map<String, dynamic> args) =>
      RuntimeSkillCapability('v2_$name', repository, contexts).execute(
        AgentCapabilityCall(
          run: run,
          name: 'v2_$name',
          arguments: args,
          executionScope: null,
        ),
      );

  for (final scenario in ['main_document', 'oversized', 'overlap']) {
    test('kernel logs controlled skill rejection: $scenario', () async {
      final original = scenario == 'overlap' ? ' a\n a\n a' : 'x' * 2000;
      const content =
          '---\nname: example\ndescription: Test\n---\nPRIVATE_SKILL_SENTINEL';
      await repository.importPackage(
        SkillPackage.fromSkillMd(content).copyWith(
          files: {
            'references/a.md': SkillFile(
              content: original,
              kind: SkillFileKind.references,
            ),
          },
        ),
        provenance: SkillProvenance.agent,
      );
      final before = repository.getPackage('example')!.toSkillMd();
      bind(SkillActor.foregroundAgent);
      contexts
          .lookup(run.id)!
          .skillLedger
          .record('example', 'references/a.md', original);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final runs = AgentRunRepository(db);
      final kernel = AgentCapabilityKernel(
        [RuntimeSkillCapability('v2_skill_manage', repository, contexts)],
        runRepository: runs,
        permissionService: AgentPermissionService(runs),
      );
      final result = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'v2_skill_manage',
          arguments: {
            'name': 'example',
            if (scenario == 'main_document') ...{
              'action': 'write_file',
              'file_path': 'SKILL.md',
              'file_content': content,
            } else ...{
              'action': 'patch',
              'file_path': 'references/a.md',
              'old_string': scenario == 'overlap' ? 'a\na' : 'x',
              'new_string': 'PRIVATE_SKILL_SENTINEL' * 5,
              'replace_all': true,
            },
          },
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: const {'v2_skill_manage'},
          ),
        ),
      );
      expect(result.data['success'], isFalse);
      final code = scenario == 'oversized' ? 'too_large' : 'invalid_arguments';
      expect(result.data['error_type'], code);
      final faultCode = scenario == 'oversized'
          ? 'too_large'
          : 'arguments_invalid';
      expect(result.faultCode, faultCode);
      expect(
        logs.join('\n'),
        contains('event=agent.capability_execution.failed'),
      );
      expect(logs.join('\n'), contains('errorCode=$faultCode'));
      expect(logs.join('\n'), isNot(contains('PRIVATE_SKILL_SENTINEL')));
      await repository.refresh();
      expect(repository.getPackage('example')!.toSkillMd(), before);
      expect(
        repository.getPackage('example')!.files['references/a.md']!.content,
        original,
      );
    });
  }

  for (final (message, code) in [
    ('Project skills are read-only.', 'permission_denied'),
    (
      'Skill changed since it was loaded. '
          'Retry in a new turn with a fresh skill snapshot.',
      'agent_skill_revision_conflict',
    ),
  ]) {
    test('skill commit refusal keeps repository cause $code', () async {
      bind(SkillActor.foregroundAgent);
      final result =
          await RuntimeSkillCapability(
            'v2_skill_manage',
            _CommitFailureRepository(message),
            contexts,
          ).execute(
            AgentCapabilityCall(
              run: run,
              name: 'v2_skill_manage',
              arguments: {
                'action': 'create',
                'name': 'example',
                'content': '---\nname: example\ndescription: Test\n---\nBody',
              },
              executionScope: null,
            ),
          );
      expect(result.data['success'], false);
      expect(result.data['error_type'], code);
    });
  }
  test('skill validation and missing target carry stable causes', () async {
    bind(SkillActor.foregroundAgent);
    for (final (args, code) in <(Map<String, dynamic>, String)>[
      ({'action': 'nonsense'}, 'invalid_arguments'),
      ({'action': 'delete', 'name': 'absent'}, 'not_found'),
      (
        {'action': 'create', 'name': 'bad name', 'content': 'x'},
        'invalid_arguments',
      ),
    ]) {
      final result = await call('skill_manage', args);
      expect(result.data['success'], false);
      expect(result.data['error_type'], code);
    }
  });
  test(
    'a tool listing and later read share the same fallback snapshot',
    () async {
      await repository.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: example\ndescription: Test\n---\nBody',
        ),
        provenance: SkillProvenance.agent,
      );
      bind(SkillActor.foregroundAgent);
      expect((await call('skills_list', {})).data['count'], 1);
      await db.customStatement('DELETE FROM agent_skill_files');
      await db.customStatement('DELETE FROM agent_skills');
      expect(
        (await call('skill_view', {'name': 'example'})).data['success'],
        true,
      );
    },
  );

  test(
    'frozen prompt missing skill differs from a model-invented name',
    () async {
      await repository.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: example\ndescription: Test\n---\nBody',
        ),
        provenance: SkillProvenance.agent,
      );
      final index = await repository.index(availableTools: {});
      final surface = ToolSurface.empty.toManifest();
      final prompt = FrozenPrompt(
        systemPrompt: renderSkillsIndex([
          for (final category in index.values)
            for (final entry in category)
              SkillIndexLine(
                category: entry.category,
                name: entry.name,
                description: entry.description57,
              ),
        ]),
        stableChars: 0,
        toolSchemas: const [],
        surface: surface,
        inputsFingerprint: 'same-structure',
        modelKey: 'model',
        frozenAt: DateTime.utc(2026),
        skillIndexNames: [
          for (final entries in index.values)
            for (final entry in entries) entry.name,
        ],
      );
      // Simulate an externally tombstoned head between turns. Ordinary
      // skill_manage delete archives the package and remains readable.
      await db.customStatement(
        "UPDATE agent_skills SET is_deleted = 1 WHERE name = 'example'",
      );
      bind(SkillActor.foregroundAgent, prompt: prompt);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final runs = AgentRunRepository(db);
      final kernel = AgentCapabilityKernel(
        [
          RuntimeSkillCapability('v2_skill_view', repository, contexts),
          RuntimeSkillCapability('v2_skill_manage', repository, contexts),
        ],
        runRepository: runs,
        permissionService: AgentPermissionService(runs),
      );
      for (final name in ['example', 'absent']) {
        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'v2_skill_view',
            arguments: {'name': name},
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: const {'v2_skill_view'},
            ),
          ),
        );
        final code = name == 'example' ? 'skill_catalog_mismatch' : 'not_found';
        expect(result.data['error_type'], code);
        expect(
          result.data['error'],
          "Skill '$name' not found. Use skills_list() to see available skills.",
        );
        expect(lines.join(), contains('errorCode=$code'));
        final managed = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'v2_skill_manage',
            arguments: {'name': name, 'action': 'delete'},
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: const {'v2_skill_manage'},
            ),
          ),
        );
        expect(managed.data['error_type'], code);
      }
    },
  );

  test(
    'listed exact names and files resolve; aliases are ordinary misses',
    () async {
      final package =
          SkillPackage.fromSkillMd(
            '---\nname: test_skill-one\ndescription: Test\n---\nBody',
          ).copyWith(
            files: const {
              'references/API.md': SkillFile(
                content: 'Bytes',
                kind: SkillFileKind.references,
              ),
            },
          );
      await repository.importPackage(
        package,
        provenance: SkillProvenance.agent,
      );
      bind(SkillActor.foregroundAgent);
      final listed = (await call('skills_list', {})).data['skills'] as List;
      for (final item in listed) {
        final result = await call('skill_view', {
          'name': (item as Map)['name'],
        });
        expect(result.data['success'], true);
        for (final paths in (result.data['linked_files'] as Map).values) {
          for (final path in paths as List) {
            expect(
              (await call('skill_view', {
                'name': item['name'],
                'file_path': path,
              })).data['success'],
              true,
            );
          }
        }
      }
      for (final name in [
        'TEST_SKILL-ONE',
        ' test_skill-one ',
        'test-skill-one',
      ]) {
        expect(
          (await call('skill_view', {'name': name})).data['error_type'],
          'not_found',
        );
      }
      expect(
        (await call('skill_view', {
          'name': package.name,
          'file_path': '${package.name}/references/API.md',
        })).data['error_type'],
        'not_found',
      );
    },
  );

  test('failed snapshot is retried in the same scope', () async {
    bind(SkillActor.foregroundAgent);
    final source = _RetrySnapshotRepository(
      await repository.snapshotForScope(),
    );
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final runs = AgentRunRepository(db);
    final kernel = AgentCapabilityKernel(
      [RuntimeSkillCapability('v2_skills_list', source, contexts)],
      runRepository: runs,
      permissionService: AgentPermissionService(runs),
    );
    Future<AgentCapabilityResult> list() => kernel.execute(
      AgentCapabilityCall(
        run: run,
        name: 'v2_skills_list',
        arguments: {},
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: const {'v2_skills_list'},
        ),
      ),
    );
    expect((await list()).faultCode, 'tool_state_invalid');
    expect(
      lines.where(
        (line) => line.contains('event=agent.capability_execution.failed'),
      ),
      hasLength(1),
    );
    expect(lines.join(), contains('errorCode=tool_state_invalid'));
    expect(lines.join(), isNot(contains('PRIVATE_SNAPSHOT')));
    expect((await list()).data['success'], true);
    expect(source.attempts, 2);
  });

  test(
    'approval scope keeps frozen names but forgets tool file evidence',
    () async {
      await repository.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: example\ndescription: Test\n---\nBody',
        ).copyWith(
          files: const {
            'references/old.md': SkillFile(
              content: 'old',
              kind: SkillFileKind.references,
            ),
          },
        ),
        provenance: SkillProvenance.agent,
      );
      final prompt = FrozenPrompt.fromJson(
        FrozenPrompt(
          systemPrompt: 'frozen bytes',
          stableChars: 0,
          toolSchemas: const [],
          surface: ToolSurface.empty.toManifest(),
          inputsFingerprint: 'same',
          modelKey: 'model',
          frozenAt: DateTime.utc(2026),
          skillIndexNames: const ['removed'],
        ).toJson(),
      );
      bind(SkillActor.foregroundAgent, prompt: prompt);
      await call('skill_view', {'name': 'example'});
      await db.customStatement('DELETE FROM agent_skill_files');
      // Approval continuation binds a fresh scope and repository snapshot.
      bind(SkillActor.foregroundAgent, prompt: prompt);
      expect(
        (await call('skill_view', {'name': 'removed'})).data['error_type'],
        'skill_catalog_mismatch',
      );
      expect(
        (await call('skill_view', {
          'name': 'example',
          'file_path': 'references/old.md',
        })).data['error_type'],
        'not_found',
      );
    },
  );

  test('unproven frozen personality block is never listing evidence', () async {
    final prompt = FrozenPrompt(
      systemPrompt:
          'Personality\n<available_skills>\n'
          '    - invented: fake\n</available_skills>',
      stableChars: 0,
      toolSchemas: const [],
      surface: ToolSurface.empty.toManifest(),
      inputsFingerprint: 'same',
      modelKey: 'model',
      frozenAt: DateTime.utc(2026),
    );
    bind(SkillActor.foregroundAgent, prompt: prompt);
    expect(
      (await call('skill_view', {'name': 'invented'})).data['error_type'],
      'not_found',
    );
  });

  test('listed whitespace file resolves exactly', () async {
    await repository.importPackage(
      SkillPackage.fromSkillMd(
        '---\nname: example\ndescription: Test\n---\nBody',
      ).copyWith(
        files: const {
          'references/guide.md ': SkillFile(
            content: 'PRIVATE_BYTES',
            kind: SkillFileKind.references,
          ),
        },
      ),
      provenance: SkillProvenance.agent,
    );
    bind(SkillActor.foregroundAgent);
    final listing = await call('skill_view', {'name': 'example'});
    final files = listing.data['linked_files'] as Map;
    final path = (files['references'] as List).single;
    final result = await call('skill_view', {
      'name': 'example',
      'file_path': path,
    });
    expect(result.data['success'], true);
    expect(result.data['error_type'], isNull);
    expect(result.data['file'], path);
    expect(result.data['content'], 'PRIVATE_BYTES');
  });

  test('unwritten files are never in a snapshot listing', () async {
    await repository.importPackage(
      SkillPackage.fromSkillMd(
        '---\nname: example\ndescription: Test\n---\nBody',
      ),
      provenance: SkillProvenance.agent,
    );
    final captured = await repository.snapshotForScope();
    await repository.commit(
      [
        SkillMutation(
          'example',
          repository
              .getPackage('example')!
              .copyWith(
                files: const {
                  'references/later.md': SkillFile(
                    content: 'Later',
                    kind: SkillFileKind.references,
                  ),
                },
              ),
        ),
      ],
      actor: SkillActor.user,
      reason: 'user_edit',
    );
    expect(captured.getPackage('example')!.files, isEmpty);
    expect(
      (await repository.snapshotForScope()).getPackage('example')!.files.keys,
      ['references/later.md'],
    );
  });

  test('listed states resolve and archived skills are omitted', () async {
    for (final state in SkillState.values) {
      final name = state.name;
      await repository.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: $name\ndescription: Test\n---\nBody',
        ).copyWith(state: state),
        provenance: SkillProvenance.agent,
      );
    }
    bind(SkillActor.foregroundAgent);
    final listing = (await call('skills_list', {})).data['skills'] as List;
    expect(listing.map((row) => (row as Map)['name']), ['active', 'stale']);
    for (final row in listing) {
      expect(
        (await call('skill_view', {
          'name': (row as Map)['name'],
        })).data['success'],
        true,
      );
    }
  });

  test('skill_view grants read-before-write for skill_manage', () async {
    await repository.importPackage(
      SkillPackage.fromSkillMd(
        '---\nname: example\ndescription: Test\n---\nOld body',
      ),
      provenance: SkillProvenance.agent,
    );
    bind(SkillActor.foregroundAgent);
    final args = {
      'action': 'patch',
      'name': 'example',
      'old_string': 'Old body',
      'new_string': 'New body',
    };
    final denied = await call('skill_manage', args);
    expect(denied.data['success'], isFalse);
    expect(denied.data['error_type'], 'permission_denied');
    expect(
      (await call('skill_view', {'name': 'example'})).data['success'],
      isTrue,
    );
    final before = await repository.snapshotForScope();
    expect((await call('skill_manage', args)).data['success'], isTrue);
    expect(before.getPackage('example')?.body, 'Old body');
    await repository.refresh();
    expect(repository.getPackage('example')?.body, 'New body');
  });

  test('background review cannot patch user or bundled skills', () async {
    for (final provenance in [SkillProvenance.user, SkillProvenance.bundled]) {
      final name = provenance.name;
      await repository.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: $name\ndescription: Test\n---\nOld body',
        ),
        provenance: provenance,
      );
    }
    bind(SkillActor.backgroundReview);
    for (final name in ['user', 'bundled']) {
      await call('skill_view', {'name': name});
      final result = await call('skill_manage', {
        'action': 'patch',
        'name': name,
        'old_string': 'Old body',
        'new_string': 'New body',
      });
      expect(result.data['success'], isFalse);
      expect(result.data['error_type'], 'permission_denied');
      expect(repository.getPackage(name)?.body, 'Old body');
    }
  });
}
