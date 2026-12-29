// SPDX-License-Identifier: MIT
part of 'agent_runtime_facade_impl.dart';

/// The copies a replayed turn sent and the saved files of its replay's
/// inputs. Each copy is bound to at most one input.
final class _ResendCopies {
  _ResendCopies(this.sent, this.sources);
  final Set<WorkspacePath> sent;
  final Set<String> sources;

  /// The copies not yet bound, with the local file each one is stored at.
  List<({WorkspaceEntry entry, String? localPath})>? free;
}

extension _RuntimeChatResend on AgentRuntimeFacadeImpl {
  Future<void> _acceptResend(
    RuntimeSendRequest request,
    _RuntimeStartReservation start,
    AgentSessionRecord session,
    Message user,
    String userMetadata,
    FrozenPrompt prompt,
  ) async {
    final store = sessions;
    if (store is! DriftSessionStore) {
      throw StateError('Resend requires atomic session persistence');
    }
    // Admission, bootstrap and lease acquisition have completed. Recheck the
    // saved turn under the runtime owner before committing either history.
    await store.acceptChatResend(
      session.id,
      user.id,
      requireCurrent: start.requireCurrent,
      prompt: prompt,
      commitVisible: () async {
        final current = await messages.getMessage(user.id);
        final saved = {
          for (final row in await attachments.getAttachmentsForMessage(user.id))
            row.filePath,
        };
        // The replay must carry exactly the files the row still names.
        if (current == null ||
            current.isDeleted ||
            current.localRevision != user.localRevision ||
            saved.length != request.attachments.length ||
            !request.attachments.every(
              (input) => saved.contains(input.sourcePath),
            )) {
          throw StateError('Resend user row changed');
        }
        final edited = await messages.prepareUserMessageForResend(
          conversationId: request.conversationId,
          userMessageId: user.id,
          content: request.text.isEmpty && request.attachments.isNotEmpty
              ? agentAttachmentOnlyMessageSentinel
              : request.text,
          tokenCount: (request.text.length / 4).ceil(),
        );
        if (edited == null) throw StateError('Resend user row unavailable');
        await messages.updateRequestMetadata(user.id, userMetadata);
      },
    );
    // The accepted turn now sends these copies; they are no longer spare.
    start.resendImports.clear();
  }

  /// The copies the saved turn of [userMessageId] sent, to be bound to the
  /// [inputs] of its replay.
  Future<_ResendCopies> _resendCopies(
    int sessionId,
    int userMessageId,
    List<RuntimeAttachmentInput> inputs,
  ) async => _ResendCopies(
    {
      for (final row in await sessions.activeMessages(sessionId))
        if (row.role == SessionRole.user && row.chatMessageId == userMessageId)
          for (final part in row.content)
            if (part
                case SessionImagePart(:final file) ||
                    SessionAttachmentPart(:final file))
              file.path,
    },
    {for (final input in inputs) input.sourcePath},
  );

  /// The copy in [copies] that [input] sends again: the one stored at the
  /// file its row names, else one with the same bytes that no other input's
  /// file names. A copy is bound to one input only. Null for a turn from
  /// older history or a copy edited since.
  Future<WorkspaceEntry?> _savedCopy(
    WorkspaceScopeBinding scope,
    RuntimeAttachmentInput input,
    _ResendCopies copies,
  ) async {
    final free = copies.free ??= [
      for (final path in copies.sent)
        if (await files.stat(scope, path) case final entry?
            when entry.kind == WorkspaceEntryKind.file)
          (entry: entry, localPath: await files.localPathFor(scope, path)),
    ];
    var index = free.indexWhere((copy) => copy.localPath == input.sourcePath);
    bool unnamed(({WorkspaceEntry entry, String? localPath}) copy) =>
        !copies.sources.contains(copy.localPath);
    if (index < 0 && free.any(unnamed)) {
      final hash = (await sha256.bind(File(input.sourcePath).openRead()).first)
          .toString();
      index = free.indexWhere(
        (copy) => unnamed(copy) && copy.entry.contentHash == hash,
      );
    }
    return index < 0 ? null : free.removeAt(index).entry;
  }

  /// The workspace copy [input] is sent from. [copies] is null for a send
  /// that is no replay. A replay reuses its turn's copy; a copy it imports is
  /// recorded so that a refused, failed or cancelled resend deletes it again.
  Future<WorkspaceEntry> _attachmentCopy(
    _RuntimeStartReservation start,
    WorkspaceScopeBinding scope,
    RuntimeAttachmentInput input,
    _ResendCopies? copies,
  ) async {
    final reused = copies == null
        ? null
        : await _savedCopy(scope, input, copies);
    if (reused != null) return reused;
    final entry = await files.importFile(
      scope,
      WorkspacePath.parse('/chat/attachments/${input.fileName}'),
      input.sourcePath,
      mimeType: input.mimeType,
      actor: WorkspaceActor.user,
      mode: WorkspaceImportMode.copy,
    );
    if (copies != null) start.resendImports.add((scope: scope, entry: entry));
    return entry;
  }

  /// Deletes the copies of a replay that was refused, failed or cancelled.
  Future<void> _discardResendImports(_RuntimeStartReservation start) async {
    for (final (:scope, :entry) in start.resendImports) {
      try {
        await files.delete(
          scope,
          entry.path,
          actor: WorkspaceActor.user,
          expectation: WorkspaceFileExpectation.revision(
            entry.revision,
            fileUuid: entry.fileUuid,
          ),
        );
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.agentOrchestratorRunDegraded,
          fields: {'phase': LogValue.token('resend_copy_cleanup')},
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    start.resendImports.clear();
  }

  /// The visible row of [previous] when that run failed and its row still
  /// shows the failure in [conversationId].
  Future<Message?> _failedRowOf(AgentRun previous, int conversationId) async {
    final id = previous.assistantMessageId;
    if (id == null) return null;
    final row = await messages.getMessage(id);
    if (row == null ||
        row.isDeleted ||
        row.conversationId != conversationId ||
        row.role != MessageRole.assistant ||
        row.status != MessageStatus.failed) {
      return null;
    }
    return row;
  }

  /// Returns a failed row to streaming, cleared for the continued answer.
  /// Its accumulated cost and receipts stay on the row.
  Future<bool> _reopenFailedRow(Message row) async {
    if (!await messages.updateStatus(row.id, MessageStatus.streaming)) {
      return false;
    }
    return messages.updateContent(row.id, '');
  }
}
