// SPDX-License-Identifier: MIT
part of 'streaming_orchestrator.dart';

/// Session-owned batch persistence and revision-aware dirty tracking.
extension _StreamingOrchestratorPersistence on StreamingOrchestrator {
  Future<bool> _flushContent(
    StreamingSession session,
    MessageRepository repo,
  ) async {
    final pending = _writeContent(session, repo).catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      // Keep dirty content for the next tick or terminal retry. The failed
      // batch is settled; its error must not abort Stop's mandatory cleanup.
      _logger.event(
        LogEvents.chatMessagePersistenceBlocked,
        fields: {'phase': LogValue.token('content_flush')},
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    });
    session.pendingContentFlush = pending;
    try {
      return await pending;
    } finally {
      session.pendingContentFlush = null;
    }
  }

  Future<bool> _writeContent(
    StreamingSession session,
    MessageRepository repo,
  ) async {
    var revision = session.contentRevision;
    var generation = session.contentGeneration;
    var chunkCount = session.unflushedContentCount;
    var expectedBytes = session.persistedContentBytes;
    final suffix = session.unflushedContent;
    if (!session.contentNeedsFullWrite && suffix.isNotEmpty) {
      if (session.persistenceDropped) return false;
      final result = await repo.appendStreamingContent(
        session.assistantMessageId,
        suffix,
        expectedBytes,
      );
      if (result == StreamingContentAppendResult.missing) {
        await _dropDeletedConversation(session);
        return false;
      }
      if (result == StreamingContentAppendResult.appended) {
        session.acknowledgeContentFlush(
          generation: generation,
          chunkCount: chunkCount,
          persistedBytes: expectedBytes + session.utf8ByteLength(suffix),
          revision: revision,
        );
        return true;
      }
    }

    // A replaced reply or a stale prefix needs one complete snapshot.
    final fullContent = session.content;
    revision = session.contentRevision;
    generation = session.contentGeneration;
    chunkCount = session.unflushedContentCount;
    expectedBytes = session.utf8ByteLength(fullContent);
    if (!await _persist(
      session,
      () =>
          repo.updateStreamingContent(session.assistantMessageId, fullContent),
    )) {
      return false;
    }
    session.acknowledgeContentFlush(
      generation: generation,
      chunkCount: chunkCount,
      persistedBytes: expectedBytes,
      revision: revision,
    );
    return true;
  }

  Future<bool> _flushReasoning(
    StreamingSession session,
    MessageRepository repo,
  ) async {
    final pending =
        _persist(
          session,
          () => session.reasoning.flush(repo, session.assistantMessageId),
        ).catchError((Object error, StackTrace stackTrace) {
          _logger.event(
            LogEvents.chatMessagePersistenceBlocked,
            fields: asyncFailureFields(
              error,
              source: 'chat_streaming',
              operation: 'reasoning_flush',
              category: 'chat',
            ),
            error: error,
            stackTrace: stackTrace,
          );
          return false;
        });
    session.pendingReasoningFlush = pending;
    try {
      return await pending;
    } finally {
      session.pendingReasoningFlush = null;
    }
  }

  void _installBatchTimer(StreamingSession session, MessageRepository repo) {
    session.dbBatchTimer = Timer.periodic(const Duration(milliseconds: 500), (
      _,
    ) async {
      if (session.isCancelled ||
          session.isComplete ||
          session.pendingContentFlush != null ||
          session.pendingReasoningFlush != null) {
        return;
      }

      if (session.contentDirty && session.shouldFlushContentOnTick()) {
        if (!await _flushContent(session, repo)) return;
      }

      if (!session.isCancelled && !session.isComplete) {
        await _flushReasoning(session, repo);
      }
    });
  }
}
