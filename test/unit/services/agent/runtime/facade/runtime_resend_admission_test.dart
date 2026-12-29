// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/message_sentinels.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/loop/loop_nudges.dart'
    show failedTurnNotice;
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

class _RefusedEdit extends MessageRepositoryImpl {
  _RefusedEdit(super.db, {required this.afterWrite});
  final bool afterWrite;

  @override
  Future<Message?> prepareUserMessageForResend({
    required int conversationId,
    required int userMessageId,
    required String content,
    required int tokenCount,
  }) async {
    if (afterWrite) {
      await super.prepareUserMessageForResend(
        conversationId: conversationId,
        userMessageId: userMessageId,
        content: content,
        tokenCount: tokenCount,
      );
    }
    return null;
  }
}

/// Chat files whose copies each live at their own local file, as in the
/// workspace store: a taken name gets a numbered one.
class _ChatFiles extends Fake implements WorkspaceFileStore {
  _ChatFiles(this.root);
  final Directory root;
  final entries = <WorkspacePath, WorkspaceEntry>{};
  final deleted = <WorkspacePath>[];
  var imports = 0;

  String _locator(WorkspaceEntry entry) =>
      '${root.path}/${entry.fileUuid}/${entry.revision}.blob';

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => entries[path];

  @override
  Future<WorkspaceEntry> importFile(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String sourceAbsolutePath, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceImportMode mode = WorkspaceImportMode.copy,
    int? originRunId,
    bool uniquify = true,
  }) async {
    var target = path;
    for (var index = 1; entries.containsKey(target); index++) {
      target = path.parent!.child('$index-${path.name}');
    }
    imports++;
    final source = File(sourceAbsolutePath);
    final bytes = source.existsSync() ? source.readAsBytesSync() : <int>[];
    final entry = WorkspaceEntry(
      fileUuid: 'copy-$imports',
      path: target,
      kind: WorkspaceEntryKind.file,
      mimeType: mimeType,
      sizeBytes: bytes.length,
      revision: 1,
      contentHash: sha256.convert(bytes).toString(),
      updatedAt: DateTime.utc(2026),
    );
    File(_locator(entry))
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    return entries[target] = entry;
  }

  @override
  Future<String?> localPathFor(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => switch (entries[path]) {
    final entry? => _locator(entry),
    null => null,
  };

  @override
  Future<bool> delete(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
  }) async {
    deleted.add(path);
    return entries.remove(path) != null;
  }
}

void main() {
  late AppDatabase db;
  late DriftSessionStore sessions;
  late ConversationRepositoryImpl conversations;
  late MessageRepositoryImpl messages;
  late Conversation chat;
  late Message target;
  late List<AgentSessionMessage> transcript;
  late int sessionId;
  late List<String> logs;

  setUp(() async {
    db = createTestDatabase();
    sessions = DriftSessionStore(db);
    conversations = ConversationRepositoryImpl(db);
    messages = MessageRepositoryImpl(db);
    chat = await conversations.createConversation(title: 'Synthetic chat');
    final session = await sessions.openChatSession(chat.id);
    sessionId = session.id;
    for (var index = 0; index < 3; index++) {
      final user = (await messages.createMessage(
        conversationId: chat.id,
        content: 'prompt $index',
        role: MessageRole.user,
      ))!;
      final answer = (await messages.createMessage(
        conversationId: chat.id,
        content: 'answer $index',
        role: MessageRole.assistant,
      ))!;
      if (index == 1) target = user;
      await sessions.append(session.id, [
        SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart(user.content)],
          chatMessageId: user.id,
        ),
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart(answer.content)],
          chatMessageId: answer.id,
        ),
      ]);
    }
    transcript = await db.select(db.agentSessionMessages).get();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    await db.close();
  });

  RuntimeSendRequest replacement([String text = 'edited prompt']) =>
      RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: false,
        text: text,
        model: harnessModel,
        identity: db.localDataIdentity,
        existingUserMessageId: target.id,
      );

  Future<void> expectOriginalHistory() async {
    expect(await messages.getMessage(target.id), target);
    expect(await db.select(db.agentSessionMessages).get(), transcript);
    await sessions.importChatHistory(sessionId, chat.id);
    expect(await db.select(db.agentSessionMessages).get(), transcript);
    expect(await messages.getMessages(chat.id), hasLength(6));
  }

  test(
    'budget refusal preserves the original prompt and active suffix',
    () async {
      final model = ScriptedModel([]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
        budgetWait: () async => true,
      );
      addTearDown(facade.dispose);

      expect(
        (await facade.send(replacement())).status,
        RuntimeSendStatus.blockedBudget,
      );
      await expectOriginalHistory();
      expect(model.seen, isEmpty);
    },
  );

  for (final leaseFailure in [false, true]) {
    test(
      'late ${leaseFailure ? 'lease' : 'catalog'} refusal preserves history',
      () async {
        final entered = Completer<void>();
        final release = Completer<UnifiedModel?>();
        final model = ScriptedModel([]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: AgentRunRepository(db),
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
          backgroundLeaseFails: leaseFailure,
          fallbackLookup: (_) {
            entered.complete();
            return release.future;
          },
        );
        addTearDown(facade.dispose);
        final sending = facade.send(replacement());
        if (!leaseFailure) {
          await entered.future.timeout(const Duration(seconds: 5));
          expect(await messages.getMessage(target.id), target);
          expect(await db.select(db.agentSessionMessages).get(), transcript);
          release.completeError(StateError('synthetic catalog refusal'));
        }
        expect((await sending).status, RuntimeSendStatus.persistenceFailed);
        expect(await messages.getMessage(target.id), target);
        expect(await db.select(db.agentSessionMessages).get(), transcript);
        expect(model.seen, isEmpty);
        expect(logs.join('\n'), contains('agent.orchestrator_run.failed'));
        expect(logs.join('\n'), isNot(contains('edited prompt')));
      },
    );
  }

  for (final afterWrite in [false, true]) {
    test(
      'refused visible edit rolls back both histories (write=$afterWrite)',
      () async {
        final model = ScriptedModel([]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: AgentRunRepository(db),
          messages: _RefusedEdit(db, afterWrite: afterWrite),
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        addTearDown(facade.dispose);
        expect(
          (await facade.send(replacement())).status,
          RuntimeSendStatus.persistenceFailed,
        );
        expect(await messages.getMessage(target.id), target);
        expect(await db.select(db.agentSessionMessages).get(), transcript);
        expect(model.seen, isEmpty);
        expect(logs.join('\n'), contains('agent.orchestrator_run.failed'));
      },
    );
  }

  for (final change in ['tool', 'missing_turn', 'user_changed', 'cancel']) {
    test('acceptance rechecks $change after held startup', () async {
      final entered = Completer<void>();
      final release = Completer<UnifiedModel?>();
      final model = ScriptedModel([]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
        fallbackLookup: (_) {
          entered.complete();
          return release.future;
        },
      );
      addTearDown(facade.dispose);
      final sending = facade.send(replacement());
      await entered.future.timeout(const Duration(seconds: 5));
      switch (change) {
        case 'tool':
          await sessions.append(sessionId, [
            const SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: [],
              toolCalls: [
                SessionToolCall(
                  id: 'c1',
                  name: 'todo_list',
                  argumentsJson: '{}',
                ),
              ],
            ),
          ]);
        case 'missing_turn':
          await sessions.rewindAfter(sessionId, 2);
        case 'user_changed':
          await messages.updateContent(target.id, 'concurrent edit');
        case 'cancel':
          await facade.stop(chat.id);
      }
      final expectedUser = await messages.getMessage(target.id);
      final expectedTranscript = await db.select(db.agentSessionMessages).get();
      release.complete(null);
      expect((await sending).status, RuntimeSendStatus.persistenceFailed);
      expect(await messages.getMessage(target.id), expectedUser);
      expect(
        await db.select(db.agentSessionMessages).get(),
        expectedTranscript,
      );
      expect(model.seen, isEmpty);
      expect(
        logs.join('\n'),
        contains(
          change == 'cancel'
              ? 'agent.orchestrator_run.cancelled'
              : 'agent.orchestrator_run.failed',
        ),
      );
    });
  }

  test(
    'a saved first audio input reuses its row without rewinding history',
    () async {
      final audio = (await messages.createMessage(
        conversationId: chat.id,
        content: 'spoken request',
        role: MessageRole.user,
      ))!;
      final model = ScriptedModel([textReply('audio answer')]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
        files: _ChatFiles(Directory.systemTemp.createTempSync('audio_files')),
      );
      addTearDown(facade.dispose);
      final result = await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: audio.content,
          existingUserMessageId: audio.id,
          // As the voice sender adopts its saved row; a replay may carry files.
          adoptExistingUserMessage: true,
          attachments: const [
            RuntimeAttachmentInput(
              sourcePath: '/synthetic/audio.wav',
              fileName: 'audio.wav',
              mimeType: 'audio/wav',
              sizeBytes: 10,
              isImage: false,
            ),
          ],
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      expect(result.status, RuntimeSendStatus.started);
      await facade
          .watchTurn(chat.id)
          .firstWhere((state) => !state.active)
          .timeout(const Duration(seconds: 5));
      expect(result.userMessageId, audio.id);
      expect(model.seen.single.map((row) => row.content), [
        'system',
        'prompt 0',
        'answer 0',
        'prompt 1',
        'answer 1',
        'prompt 2',
        'answer 2',
        'spoken request',
      ]);
      expect(
        (await db.select(db.agentSessionMessages).get()).take(6),
        transcript,
      );
      expect(await messages.getMessages(chat.id), hasLength(8));
    },
  );

  for (final edited in [false, true]) {
    test(
      '${edited ? 'edit' : 'regenerate'} stays committed after an admitted provider 400',
      () async {
        final called = Completer<void>();
        final fail = Completer<void>();
        final text = edited ? 'edited prompt' : target.content;
        final model = ScriptedModel([
          () async* {
            // Inspect persistence while the accepted provider call is held,
            // before its eventual failure can affect settlement.
            called.complete();
            await fail.future;
            yield* badRequestReply()();
          },
        ]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: AgentRunRepository(db),
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        addTearDown(facade.dispose);
        final result = await facade.send(replacement(text));
        expect(result.status, RuntimeSendStatus.started);
        await called.future.timeout(const Duration(seconds: 5));
        expect((await messages.getMessage(target.id))!.content, text);
        expect(
          (await sessions.activeMessages(sessionId)).map((row) => row.text),
          ['prompt 0', 'answer 0', text],
        );
        expect(
          await messages.commitUserMessageResend(
            conversationId: chat.id,
            userMessageId: target.id,
            assistantMessageId: result.assistantMessageId!,
          ),
          isTrue,
        );

        fail.complete();
        final end = await facade
            .watchTurn(chat.id)
            .firstWhere((state) => !state.active)
            .timeout(const Duration(seconds: 5));
        expect(end.lastStopReason, TurnStopReason.modelFailed);
        expect((await messages.getMessage(target.id))!.content, text);
        expect(
          (await sessions.activeMessages(sessionId)).map((row) => row.text),
          ['prompt 0', 'answer 0', text, failedTurnNotice],
        );
        final visible = await messages.getMessages(chat.id);
        expect(visible.map((row) => row.id), [
          transcript[0].chatMessageId,
          transcript[1].chatMessageId,
          target.id,
          result.assistantMessageId,
        ]);
        expect(visible.last.status, MessageStatus.failed);
        expect(model.seen.single.map((row) => row.content), [
          'system',
          'prompt 0',
          'answer 0',
          text,
        ]);
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.runtime_observation.degraded'),
              contains('origin=model_attempt_stream'),
              contains('reason=provider_rejected'),
              contains('errorCode=api_unclassified'),
            ),
          ),
        );
        expect(logs.join('\n'), isNot(contains('edited prompt')));
      },
    );

    test(
      '${edited ? 'edit' : 'regenerate'} sends the prefix and accepted replacement only',
      () async {
        final model = ScriptedModel([textReply('new answer')]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: AgentRunRepository(db),
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        addTearDown(facade.dispose);
        final text = edited ? 'edited prompt' : target.content;
        final result = await facade.send(replacement(text));
        expect(result.status, RuntimeSendStatus.started);
        await facade
            .watchTurn(chat.id)
            .firstWhere((state) => !state.active)
            .timeout(const Duration(seconds: 5));
        expect((await messages.getMessage(target.id))!.content, text);
        expect(model.seen.single.map((row) => row.content), [
          'system',
          'prompt 0',
          'answer 0',
          text,
        ]);
        final active = await sessions.activeMessages(sessionId);
        expect(active.map((row) => row.text), [
          'prompt 0',
          'answer 0',
          text,
          'new answer',
        ]);
        expect(
          await messages.commitUserMessageResend(
            conversationId: chat.id,
            userMessageId: target.id,
            assistantMessageId: result.assistantMessageId!,
          ),
          isTrue,
        );
        expect(
          (await messages.getMessages(chat.id)).map((row) => row.content),
          ['prompt 0', 'answer 0', text, 'new answer'],
        );
      },
    );
  }

  group('a turn with saved files', () {
    late _ChatFiles files;
    late AttachmentRepository rows;

    setUp(() {
      files = _ChatFiles(Directory.systemTemp.createTempSync('chat_files'));
      addTearDown(() => files.root.deleteSync(recursive: true));
      rows = AttachmentRepository(db);
    });

    WorkspaceScopeBinding chatScope() =>
        WorkspaceScopeBinding(conversationId: chat.id);

    /// A user turn whose photos the runtime imported and sent. With
    /// [sent] false its files stay where an older send saved them, and its
    /// session row is text only, as chat history imports it.
    Future<Message> fileTurn(
      List<(String, List<int>)> photos, {
      bool sent = true,
    }) async {
      final user = (await messages.createMessage(
        conversationId: chat.id,
        content: 'what is this?',
        role: MessageRole.user,
      ))!;
      final answer = (await messages.createMessage(
        conversationId: chat.id,
        content: 'a photo',
        role: MessageRole.assistant,
      ))!;
      final parts = <SessionContentPart>[
        const SessionTextPart('what is this?'),
      ];
      for (final (name, bytes) in photos) {
        final picked = File('${files.root.path}/picked/${bytes.first}/$name')
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes);
        var filePath = picked.path;
        if (sent) {
          final entry = await files.importFile(
            chatScope(),
            WorkspacePath.parse('/chat/attachments/$name'),
            picked.path,
            mimeType: 'image/png',
            actor: WorkspaceActor.user,
          );
          filePath = (await files.localPathFor(chatScope(), entry.path))!;
          parts.add(
            SessionImagePart(
              file: WorkspaceFileRef(
                fileUuid: entry.fileUuid,
                path: entry.path,
                revision: entry.revision,
              ),
              mimeType: 'image/png',
            ),
          );
        }
        await rows.createAttachment(
          messageId: user.id,
          filePath: filePath,
          fileName: name,
          type: AttachmentType.image,
          fileSize: bytes.length,
          mimeType: 'image/png',
        );
      }
      await sessions.append(sessionId, [
        SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: parts,
          chatMessageId: user.id,
        ),
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('a photo')],
          chatMessageId: answer.id,
        ),
      ]);
      return user;
    }

    /// The request the chat sender builds from the user row's saved files.
    Future<RuntimeSendRequest> resendOf(Message user, {String? text}) async =>
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: text ?? user.content,
          model: harnessModel,
          identity: db.localDataIdentity,
          existingUserMessageId: user.id,
          attachments: [
            for (final row in await rows.getAttachmentsForMessage(user.id))
              RuntimeAttachmentInput(
                sourcePath: row.filePath,
                fileName: row.fileName,
                mimeType: row.mimeType!,
                sizeBytes: row.fileSize,
                isImage: true,
              ),
          ],
        );

    AgentRuntimeFacadeImpl facadeWith({bool leaseFails = false}) {
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: ScriptedModel([textReply('again'), textReply('again')]),
        gateway: CountingGateway(),
        backgroundLeaseFails: leaseFails,
        files: files,
      );
      addTearDown(facade.dispose);
      return facade;
    }

    Future<void> resend(
      AgentRuntimeFacadeImpl facade,
      Message user, {
      String? text,
    }) async {
      final result = await facade.send(await resendOf(user, text: text));
      expect(result.status, RuntimeSendStatus.started);
      expect(result.userMessageId, user.id);
      await facade
          .watchTurn(chat.id)
          .firstWhere((state) => !state.active)
          .timeout(const Duration(seconds: 5));
    }

    /// The copies the turn of [user] now sends, from its one session row.
    Future<List<String>> sentCopies(Message user) async {
      final turn = (await sessions.activeMessages(sessionId)).where(
        (row) => row.role == SessionRole.user && row.chatMessageId == user.id,
      );
      expect(turn, hasLength(1));
      return [
        for (final part in turn.single.content.whereType<SessionImagePart>())
          part.file.fileUuid,
      ];
    }

    test('two photos of one name are sent again, each its own file', () async {
      final user = await fileTurn([
        ('photo.png', [1]),
        ('photo.png', [2]),
      ]);
      final saved = await rows.getAttachmentsForMessage(user.id);
      final facade = facadeWith();

      for (var attempt = 0; attempt < 2; attempt++) {
        await resend(facade, user);
        expect(await sentCopies(user), ['copy-1', 'copy-2']);
      }
      expect(files.imports, 2);
      expect(files.deleted, isEmpty);
      expect(await rows.getAttachmentsForMessage(user.id), saved);
      expect(
        logs.join('\n'),
        isNot(contains('agent.orchestrator_run.degraded')),
      );
    });

    for (final sent in [true, false]) {
      test('two photos of the same bytes${sent ? '' : ' from older history'} '
          'are sent again, each its own copy', () async {
        final user = await fileTurn([
          ('a.png', [8]),
          ('b.png', [8]),
        ], sent: sent);
        final saved = await rows.getAttachmentsForMessage(user.id);
        final facade = facadeWith();

        for (var attempt = 0; attempt < 2; attempt++) {
          await resend(facade, user);
          expect(await sentCopies(user), ['copy-1', 'copy-2']);
        }
        expect(files.imports, 2);
        // No copy is left that the turn does not send.
        expect(files.entries.values.map((entry) => entry.fileUuid), [
          'copy-1',
          'copy-2',
        ]);
        expect(files.deleted, isEmpty);
        expect(await rows.getAttachmentsForMessage(user.id), saved);
      });
    }

    test('a photo from older history is copied once, then reused', () async {
      final user = await fileTurn([
        ('photo.png', [3]),
      ], sent: false);
      final saved = await rows.getAttachmentsForMessage(user.id);
      final facade = facadeWith();

      await resend(facade, user);
      expect(await sentCopies(user), ['copy-1']);
      await resend(facade, user);
      expect(await sentCopies(user), ['copy-1']);
      expect(files.imports, 1);
      expect(files.entries.keys.map((path) => path.name), ['photo.png']);
      expect(await rows.getAttachmentsForMessage(user.id), saved);
    });

    test('a refused resend deletes the copy it made', () async {
      final user = await fileTurn([
        ('photo.png', [4]),
      ], sent: false);
      final saved = await rows.getAttachmentsForMessage(user.id);
      final before = await db.select(db.agentSessionMessages).get();

      final result = await facadeWith(
        leaseFails: true,
      ).send(await resendOf(user));

      expect(result.status, RuntimeSendStatus.persistenceFailed);
      expect(files.imports, 1);
      expect(files.deleted, [
        WorkspacePath.parse('/chat/attachments/photo.png'),
      ]);
      expect(files.entries, isEmpty);
      expect(await rows.getAttachmentsForMessage(user.id), saved);
      expect(await db.select(db.agentSessionMessages).get(), before);
    });

    test('a photo-only resend keeps the placeholder on its row', () async {
      final user = await fileTurn([
        ('photo.png', [7]),
      ]);

      await resend(facadeWith(), user, text: '');

      final row = (await messages.getMessage(user.id))!;
      expect(row.content, agentAttachmentOnlyMessageSentinel);
      final turn = (await sessions.activeMessages(sessionId)).singleWhere(
        (entry) =>
            entry.role == SessionRole.user && entry.chatMessageId == user.id,
      );
      expect(turn.content.whereType<SessionTextPart>(), isEmpty);
      expect(await sentCopies(user), ['copy-1']);
    });

    test('a resend refuses a file its row does not name', () async {
      final user = await fileTurn([
        ('photo.png', [5]),
      ]);
      final saved = await rows.getAttachmentsForMessage(user.id);
      final before = await db.select(db.agentSessionMessages).get();
      final request = await resendOf(user);
      final other = File('${files.root.path}/other.png')..writeAsBytesSync([6]);

      final result = await facadeWith().send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: request.text,
          model: harnessModel,
          identity: db.localDataIdentity,
          existingUserMessageId: user.id,
          attachments: [
            RuntimeAttachmentInput(
              sourcePath: other.path,
              fileName: 'photo.png',
              mimeType: 'image/png',
              sizeBytes: 1,
              isImage: true,
            ),
          ],
        ),
      );

      expect(result.status, RuntimeSendStatus.persistenceFailed);
      expect(files.imports, 1);
      expect(await rows.getAttachmentsForMessage(user.id), saved);
      expect(await db.select(db.agentSessionMessages).get(), before);
    });
  });
}
