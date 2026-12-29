// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/workspace_text_reader.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_bootstrap.dart'
    as bootstrap;
import 'package:unboundchat/services/agent/runtime/identity/runtime_context_file_reader.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_run_ownership.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';

import '../../../../../helpers/runtime_privacy_fixture.dart';
import '../../../../features/workspace/data/workspace_document_snapshot_test.dart';

/// Counts real extraction from captured bytes, never mutable readText pages.
class CountingWorkspaceReader extends WorkspaceTextReader {
  int calls = 0;
  Future<void> Function()? afterParse;
  @override
  Future<WorkspaceTextSnapshot> loadBytes(
    WorkspaceEntry entry,
    Uint8List bytes, {
    void Function()? checkCurrent,
    Future<void>? cancellationSignal,
  }) async {
    calls++;
    final parsed = await super.loadBytes(
      entry,
      bytes,
      checkCurrent: checkCurrent,
      cancellationSignal: cancellationSignal,
    );
    await afterParse?.call();
    checkCurrent?.call();
    return parsed;
  }
}

class _Personalities extends Fake implements PersonalityResolver {
  @override
  Future<({String name, String content})?> forConversation(
    int conversationId,
  ) async => null;
}

class _PromptMemory extends Fake implements MemorySnapshotSource {
  @override
  Future<FrozenMemorySnapshot?> snapshot({
    required bool memoryEnabled,
    required bool userProfileEnabled,
  }) async => null;
}

class _Memory extends Fake implements MemoryRepository {}

class _ModelService extends Fake implements AgentModelService {}

class _Contexts extends Fake implements RuntimeRunContextRegistry {}

class _Registry extends Fake implements ToolRegistry {
  @override
  Future<ToolSurface> build(ToolSurfaceRequest request) async =>
      ToolSurface.empty;
}

class _Models extends Fake implements AgentModelResolver {
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      const ModelCapabilityProfile(
        supportsTools: false,
        supportsServerWebSearch: false,
        supportsVision: false,
        replayKind: ProviderReplayKind.none,
        contextLength: 8192,
        cacheRoute: PromptCacheRoute.none,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DocumentSnapshotFixture fixture;
  late CountingWorkspaceReader reader;
  late DriftWorkspaceFileStore files;
  setUp(() async {
    fixture = DocumentSnapshotFixture();
    await fixture.open();
    reader = CountingWorkspaceReader();
    files = DriftWorkspaceFileStore(
      fixture.db,
      fixture.storage,
      reader: reader,
      legacyProjects: fixture.files.legacyProjects,
    );
  });
  tearDown(() => fixture.close());

  for (final count in [2105, 10005]) {
    test(
      'real immutable context count=$count preserves original10000 prefix with one extraction',
      () async {
        final original = List.generate(count, (i) => 'line$i').join('\n');
        await fixture.write('/home/context.txt', utf8.encode(original));
        final result = await readRuntimeContextFile(
          files,
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/context.txt'),
        );
        expect(
          result,
          List.generate(
            count < 10000 ? count : 10000,
            (i) => 'line$i',
          ).join('\n'),
        );
        expect(reader.calls, 1);
      },
    );
  }

  test(
    'head rewrite during one extraction cannot mix later context pages',
    () async {
      final original = List.generate(2105, (i) => 'old$i').join('\n');
      await fixture.write('/home/context.txt', utf8.encode(original));
      reader.afterParse = () async {
        reader.afterParse = null;
        await fixture.write(
          '/home/context.txt',
          utf8.encode('replacement head'),
        );
      };
      expect(
        await readRuntimeContextFile(
          files,
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/context.txt'),
        ),
        original,
      );
      expect(reader.calls, 1);
      expect(
        (await fixture.files.stat(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/context.txt'),
        ))!.revision,
        2,
      );
    },
  );

  test(
    'actual DOCX source is extracted once beyond two thousand lines',
    () async {
      final body = List.generate(2105, (i) => 'doc$i').join('\n');
      final doc = await const AgentDocumentService().buildDocx(
        fileName: 'source',
        content: body,
      );
      await fixture.write('/home/source.docx', doc.bytes);
      final result = await readRuntimeContextFile(
        files,
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/source.docx'),
      );
      expect(result, contains('doc2104'));
      expect(reader.calls, 1);
    },
  );

  test(
    'pure prefix preserves blank and trailing lines without mutable reopen',
    () async {
      const body = '\nfirst\n\nlast\n';
      await fixture.write('/home/context.txt', utf8.encode(body));
      final selected = await readRuntimeWorkspaceText(
        files,
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/context.txt'),
      );
      expect(selected.totalLines, 5);
      expect(selected.prefix(2), '\nfirst');
      expect(selected.prefix(10000), body);
      expect(reader.calls, 1);
    },
  );

  test(
    'production identity returns null when SOUL is absent and text verbatim when present',
    () async {
      final literal = bootstrap.WorkspaceIdentityService(files);
      expect(await literal.soulDocument(), isNull);
      await fixture.write('/home/SOUL.md', utf8.encode('  chosen identity\n'));
      expect(await literal.soulDocument(), '  chosen identity\n');
      expect(reader.calls, 1);
    },
  );

  var visualLevel = VisualsLevel.normal;
  PromptInputsResolver promptResolver() => PromptInputsResolver(
    chatSettings: () async => AgentChatSettings(visualsLevel: visualLevel),
    identity: bootstrap.WorkspaceIdentityService(files),
    personalities: _Personalities(),
    files: files,
    skills: const bootstrap.EmptyRuntimeSkillIndex(),
    memory: _PromptMemory(),
    environment: const bootstrap.DeviceRuntimeEnvironmentProbe(),
    texts: const HermesPromptTextsAdapter(),
  );

  test('resolver reads global visual settings again for each turn', () async {
    final session = await DriftSessionStore(fixture.db).openChatSession(1);
    final resolver = promptResolver();
    for (final level in VisualsLevel.values) {
      visualLevel = level;
      final inputs = await resolver.resolve(
        session: session,
        projectId: null,
        model: const UnifiedModel(
          id: 'test',
          name: 'Synthetic',
          provider: ApiProviderType.openRouter,
        ),
        surface: ToolSurface.empty,
        privateChat: true,
        settings: const AgentRuntimeSettings(),
      );
      expect(inputs.visualsLevel, level);
    }
    visualLevel = VisualsLevel.normal;
  });

  test(
    'project prompt captures exact project scope once beyond two thousand lines',
    () async {
      final original = List.generate(2105, (i) => 'project1-$i').join('\n');
      await fixture.write('/project/AGENTS.md', utf8.encode(original));
      await fixture.db.customStatement(
        "INSERT INTO projects(name) VALUES('other project')",
      );
      await files.writeBytes(
        const WorkspaceScopeBinding(projectId: 2),
        WorkspacePath.parse('/project/AGENTS.md'),
        Uint8List.fromList(utf8.encode('foreign project')),
        mimeType: 'text/markdown',
        actor: WorkspaceActor.user,
      );
      final sessions = DriftSessionStore(fixture.db);
      final session = await sessions.openChatSession(1);
      final inputs = await promptResolver().resolve(
        session: session,
        projectId: 1,
        model: const UnifiedModel(
          id: 'test',
          name: 'Synthetic',
          provider: ApiProviderType.openRouter,
        ),
        surface: ToolSurface.empty,
        privateChat: true,
        settings: const AgentRuntimeSettings(),
      );
      expect(inputs.projectAgentsMd, original);
      expect(inputs.projectAgentsMd, isNot(contains('foreign project')));
      expect(reader.calls, 1);
    },
  );

  test(
    'bootstrap joins held actual project read before cancellation and never publishes a late prompt',
    () async {
      await fixture.db.customStatement(
        'UPDATE conversations SET project_id=1 WHERE id=1',
      );
      await fixture.write(
        '/project/AGENTS.md',
        utf8.encode('held project policy'),
      );
      final conversation = await fixture.db
          .select(fixture.db.conversations)
          .getSingle();
      final sessions = DriftSessionStore(fixture.db);
      final session = await sessions.openChatSession(conversation.id);
      final assistantId = await fixture.db
          .into(fixture.db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: '',
              role: MessageRole.assistant,
              status: MessageStatus.streaming,
            ),
          );
      final entered = Completer<void>();
      final release = Completer<void>();
      final cancelled = Completer<void>();
      reader.afterParse = () async {
        entered.complete();
        await release.future;
      };
      final owner = bootstrap.TurnBootstrap(
        sessions: sessions,
        runs: AgentRunRepository(fixture.db),
        registry: _Registry(),
        models: _Models(),
        files: files,
        memory: _Memory(),
        contexts: _Contexts(),
        promptInputs: promptResolver(),
        promptAssembler: const PromptAssembler(HermesPromptTextsAdapter()),
      );
      var settled = false;
      var bound = false;
      final pending = expectLater(
        owner.prepare(
          session: session,
          conversation: conversation,
          model: const UnifiedModel(
            id: 'test',
            name: 'Synthetic',
            provider: ApiProviderType.openRouter,
          ),
          service: _ModelService(),
          chatSettings: AgentChatSettings(),
          settings: const AgentRuntimeSettings(),
          assistantMessageId: assistantId,
          userText: 'synthetic request',
          cancelled: cancelled.future,
          requireCurrent: () {
            if (cancelled.isCompleted) throw const AgentRunCancelledException();
          },
          tokenFor: (run) {
            bound = true;
            return AgentRunCancellationToken(
              runId: run.id,
              syncId: run.syncId!,
              initialMaxToolIterations: 10,
            );
          },
        ),
        throwsA(isA<AgentRunCancelledException>()),
      ).then<void>((_) => settled = true);
      await entered.future;
      cancelled.complete();
      await Future<void>.value();
      expect(settled, false);
      expect((await sessions.getSession(session.id))!.frozenPrompt, isNull);
      expect(await fixture.db.select(fixture.db.agentRuns).get(), isEmpty);
      release.complete();
      await pending;
      expect(settled, true);
      expect(bound, false);
      expect((await sessions.getSession(session.id))!.frozenPrompt, isNull);
      expect(await fixture.db.select(fixture.db.agentRuns).get(), isEmpty);
      expect(reader.calls, 1);
    },
  );

  test(
    'identity corruption cannot silently fall back to built-in identity',
    () async {
      await fixture.write('/home/SOUL.md', utf8.encode('real identity'));
      final path = WorkspacePath.parse('/home/SOUL.md');
      final row = await fixture.db
          .customSelect(
            "SELECT storage_path FROM workspace_files WHERE path='SOUL.md'",
          )
          .getSingle();
      await File(
        fixture.storage.absolute(row.read<String>('storage_path')),
      ).writeAsString('corrupt');
      await expectLater(
        bootstrap.WorkspaceIdentityService(files).soulDocument(),
        throwsA(isA<WorkspaceException>()),
      );
      await expectLater(
        bootstrap.WorkspaceIdentityService(files).soulDocument(),
        throwsA(isA<WorkspaceException>()),
      );
      expect(reader.calls, 0);
      expect(
        (await fixture.files.stat(
          DocumentSnapshotFixture.scope,
          path,
        ))!.revision,
        1,
      );
    },
  );

  test(
    'legacy authored preview remains deliberate and separately unproved',
    () async {
      await fixture.legacy(
        'owned.bin',
        mapped: false,
        hashed: false,
        preview: 'authored legacy prompt',
      );
      final result = await readRuntimeWorkspaceText(
        files,
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/project/owned.bin'),
      );
      expect(result.prefix(10000), 'authored legacy prompt');
      expect(result.derivation, WorkspaceTextDerivation.legacyStoredPreview);
      expect(result.snapshot.source, WorkspaceSnapshotSource.legacyObserved);
      expect(result.snapshot.text, '');
      expect(result.snapshot.extractionAvailable, false);
    },
  );

  test(
    'private authenticated PDF cannot select a forged cached preview',
    () async {
      final private = await fixture.privatePdf(
        utf8.encode('%PDF-private-original'),
      );
      await fixture.preview('/home/private.pdf', 'forged plaintext cache');
      fixture.pdf.text = 'authenticated extraction';
      final result = await readRuntimeWorkspaceText(
        private.adapter,
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/private.pdf'),
      );
      expect(result.text, 'authenticated extraction');
      expect(result.derivation, WorkspaceTextDerivation.actualBytes);
      expect(
        result.snapshot.source,
        WorkspaceSnapshotSource.privateAuthenticated,
      );
      expect(result.snapshot.storedPreview, isNull);
      expect(fixture.pdf.calls, 1);
    },
  );

  test(
    'held captured extraction keeps original generation drain pending and denies old result',
    () async {
      await fixture.write('/home/context.txt', utf8.encode('old owner'));
      final entered = Completer<void>();
      final release = Completer<void>();
      reader.afterParse = () async {
        entered.complete();
        await release.future;
      };
      final outcome = expectLater(
        readRuntimeContextFile(
          files,
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/context.txt'),
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      await entered.future;
      var drained = false;
      final drain = fixture.admission.closeAndWait().then<void>(
        (_) => drained = true,
      );
      await Future<void>.value();
      expect(drained, false);
      expect(
        () => fixture.admission.open(fixture.db.localDataIdentity),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      release.complete();
      await outcome;
      await drain;
      expect(drained, true);
    },
  );

  ScheduledRunOwner owner() => ScheduledRunOwner(
    ScheduleRunAuthority(
      identity: fixture.db.localDataIdentity,
      barrier: fixture.admission,
      generation: fixture.admission.graphGeneration,
      privacyPolicy: runtimePrivacyPolicyFixture,
      beginTransfer: () => null,
    ),
  );

  test(
    'scheduled joined read registers before action and Stop cannot orphan held work',
    () async {
      final run = owner();
      final entered = Completer<void>();
      final release = Completer<void>();
      final pending = run.readJoined(() async {
        entered.complete();
        await release.future;
        return 'old result';
      });
      final failure = expectLater(
        pending,
        throwsA(isA<AgentRunCancelledException>()),
      );
      await entered.future;
      run.cancel();
      var finished = false;
      final settling = run.settle().then<void>((_) => finished = true);
      await Future<void>.value();
      expect(finished, false);
      release.complete();
      await failure;
      await settling;
      expect(finished, true);
      await expectLater(
        run.readJoined(() async => 'cannot reattach'),
        throwsA(isA<AgentRunCancelledException>()),
      );
    },
  );

  test(
    'ordinary settled read error propagates without permanent cleanup quarantine',
    () async {
      final run = owner();
      final original = StateError('synthetic clean read failure');
      await expectLater(
        run.readJoined(() async => throw original),
        throwsA(same(original)),
      );
      expect(
        await run.readJoined(() async => 'clean next read'),
        'clean next read',
      );
      await run.settle();
    },
  );

  test(
    'scheduled native debt retains identical owner and native join through actual settlement',
    () async {
      final run = owner();
      final native = Object();
      final retired = Completer<void>();
      final debt = CodeNativeCleanupDebt(
        owner: native,
        actualRetirement: retired.future,
      );
      await expectLater(
        run.readJoined(() async => throw debt),
        throwsA(same(debt)),
      );
      expect(debt.owner, same(native));
      expect(debt.actualRetirement, same(retired.future));
      var finished = false;
      final settlement = run.settle().then<void>((_) => finished = true);
      await Future<void>.value();
      expect(finished, false);
      retired.complete();
      await settlement;
      expect(finished, true);
    },
  );

  test(
    'failed actual native join reports the same failure instead of a successful owner completion',
    () async {
      final run = owner();
      final retired = Completer<void>();
      final debt = CodeNativeCleanupDebt(
        owner: Object(),
        actualRetirement: retired.future,
      );
      await expectLater(
        run.readJoined(() async => throw debt),
        throwsA(same(debt)),
      );
      final original = StateError('synthetic unproved native close');
      final settlement = expectLater(run.settle(), throwsA(same(original)));
      final completion = expectLater(run.completion, throwsA(same(original)));
      retired.completeError(original);
      await settlement;
      await completion;
    },
  );
}
