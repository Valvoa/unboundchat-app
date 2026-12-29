// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show MessageRole;
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'runtime_facade_harness.dart';

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

/// Real native SQLite chat and workspace store under one temp root.
class _ChatStore {
  late Directory root;
  late AppDatabase db;
  late WorkspaceStoragePaths storage;
  late DriftWorkspaceFileStore files;
  late PathProviderPlatform previousPaths;

  Future<void> open() async {
    root = await Directory.systemTemp.createTemp('attachment-import-store-');
    db = AppDatabase.forTesting(
      NativeDatabase(File('${root.path}/source.sqlite')),
    );
    await db.customStatement("INSERT INTO conversations(title) VALUES('chat')");
    previousPaths = PathProviderPlatform.instance;
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(root);
    storage = WorkspaceStoragePaths(
      await Directory('${root.path}/blobs').create(),
      identity: db.localDataIdentity,
      admission: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
    );
    files = DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => storage),
      ),
    );
  }

  Future<void> close() async {
    await db.close();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPaths;
    await root.delete(recursive: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const conversationId = 1;
  // The store's conversation has no project, so /chat/ is chat-scoped.
  const scope = WorkspaceScopeBinding(conversationId: conversationId);
  late _ChatStore fixture;
  late Directory inputs;
  late MessageRepositoryImpl messages;
  late ScriptedModel model;
  late AgentRuntimeFacadeImpl facade;
  late List<String> logs;
  late RuntimeAttachmentInput small;
  late RuntimeAttachmentInput big;

  setUp(() async {
    fixture = _ChatStore();
    await fixture.open();
    inputs = await Directory.systemTemp.createTemp('attachment-import-input-');
    final smallFile = File('${inputs.path}/a.txt')..writeAsStringSync('small');
    small = RuntimeAttachmentInput(
      sourcePath: smallFile.path,
      fileName: 'a.txt',
      mimeType: 'text/plain',
      sizeBytes: smallFile.lengthSync(),
      isImage: false,
    );
    // Sparse: one byte over the 25 MiB store limit, no bytes written.
    final bigFile = File('${inputs.path}/big.pdf');
    bigFile.openSync(mode: FileMode.write)
      ..truncateSync(26214401)
      ..closeSync();
    big = RuntimeAttachmentInput(
      sourcePath: bigFile.path,
      fileName: 'big.pdf',
      mimeType: 'application/pdf',
      sizeBytes: 26214401,
      isImage: false,
    );
    // Same workspace root as the store, as in production.
    messages = MessageRepositoryImpl(
      fixture.db,
      null,
      () async => fixture.storage,
    );
    model = ScriptedModel([textReply('ok')]);
    facade = buildHarnessFacade(
      db: fixture.db,
      sessions: DriftSessionStore(fixture.db),
      runs: AgentRunRepository(fixture.db),
      messages: messages,
      conversations: ConversationRepositoryImpl(fixture.db),
      model: model,
      gateway: CountingGateway(),
      files: fixture.files,
    );
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    facade.dispose();
    await fixture.close();
    await inputs.delete(recursive: true);
  });

  Future<RuntimeSendResult> send(
    String text,
    List<RuntimeAttachmentInput> attachments, {
    int? existingUserMessageId,
  }) => facade.send(
    RuntimeSendRequest(
      conversationId: conversationId,
      isNewConversation: existingUserMessageId == null,
      text: text,
      attachments: attachments,
      model: harnessModel,
      identity: fixture.db.localDataIdentity,
      existingUserMessageId: existingUserMessageId,
      adoptExistingUserMessage: existingUserMessageId != null,
    ),
  );

  Future<int> userRows() async =>
      (await fixture.db.select(fixture.db.messages).get())
          .where(
            (row) =>
                row.conversationId == conversationId &&
                row.role == MessageRole.user &&
                !row.isDeleted,
          )
          .length;

  Future<int> attachmentRows() async =>
      (await fixture.db.select(fixture.db.attachments).get()).length;

  int storedFiles() =>
      fixture.storage.root.listSync(recursive: true).whereType<File>().length;

  Future<WorkspaceEntry?> stat(String path) =>
      fixture.files.stat(scope, WorkspacePath.parse(path));

  test('a fresh send whose files cannot be stored leaves nothing behind, '
      'and later history does not carry its text', () async {
    // An earlier message's file holds the name the new copy would take.
    final other = File('${inputs.path}/other.txt')..writeAsStringSync('older');
    final earlier = await fixture.files.importFile(
      scope,
      WorkspacePath.parse('/chat/attachments/a.txt'),
      other.path,
      mimeType: 'text/plain',
      actor: WorkspaceActor.user,
    );
    final filesBefore = storedFiles();

    final first = await send('test', [small, big]);
    expect(first.status, RuntimeSendStatus.persistenceFailed);
    expect(first.userMessageId, isNull);
    expect(await userRows(), 0);
    expect(await attachmentRows(), 0);
    expect(await stat('/chat/attachments/a (1).txt'), isNull);
    final kept = (await stat('/chat/attachments/a.txt'))!;
    expect(kept.fileUuid, earlier.fileUuid);
    expect(kept.revision, earlier.revision);
    expect(File(small.sourcePath).readAsStringSync(), 'small');
    // A soft delete: the copy's blob stays for its revision history.
    expect(storedFiles(), filesBefore + 1);
    expect(logs.join('\n'), contains('phase=attachment_import'));
    expect(logs.join('\n'), isNot(contains('phase=turn_prepare')));

    final second = await send('test', [small, big]);
    expect(second.status, RuntimeSendStatus.persistenceFailed);
    expect(second.userMessageId, isNull);
    expect(await userRows(), 0);
    expect(await attachmentRows(), 0);
    expect(await stat('/chat/attachments/a (1).txt'), isNull);
    expect(await stat('/chat/attachments/a (2).txt'), isNull);

    final third = await send('hello', const []);
    expect(third.status, RuntimeSendStatus.started);
    await facade
        .watchTurn(conversationId)
        .firstWhere((state) => !state.active && state.lastStopReason != null);
    final history = jsonEncode([
      for (final message in model.seen.single) message.content,
    ]);
    expect(history, contains('hello'));
    expect(history, isNot(contains('test')));
  });

  test('a send that reuses its saved row keeps that row', () async {
    final row = (await messages.createMessage(
      conversationId: conversationId,
      content: 'voice',
      role: MessageRole.user,
    ))!;

    final result = await send('voice', [big], existingUserMessageId: row.id);

    expect(result.status, RuntimeSendStatus.persistenceFailed);
    expect(result.userMessageId, row.id);
    final kept = await messages.getMessage(row.id);
    expect(kept, isNotNull);
    expect(kept!.isDeleted, isFalse);
  });
}
