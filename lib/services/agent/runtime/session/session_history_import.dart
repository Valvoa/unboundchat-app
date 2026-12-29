// SPDX-License-Identifier: MIT
part of 'drift_session_store.dart';

extension _ChatHistoryImport on DriftSessionStore {
  Future<int> _importChatHistory(
    int sessionId,
    int conversationId, {
    int? beforeMessageId,
  }) => _db.transaction(() async {
    await _attachScheduledDeliveries(sessionId);
    final visible =
        await (_db.select(_db.messages)
              ..where(
                (m) =>
                    m.conversationId.equals(conversationId) &
                    m.isDeleted.equals(false) &
                    (beforeMessageId == null
                        ? const Constant(true)
                        : m.id.isSmallerThanValue(beforeMessageId)) &
                    m.role.isIn([
                      MessageRole.user.name,
                      MessageRole.assistant.name,
                    ]),
              )
              ..orderBy([(m) => OrderingTerm.desc(m.id)])
              ..limit(200))
            .get();
    if (visible.isEmpty) return 0;
    final transcript = _db.agentSessionMessages;
    final linked =
        await (_db.selectOnly(transcript, distinct: true)
              ..addColumns([transcript.chatMessageId])
              ..where(
                transcript.sessionId.equals(sessionId) &
                    transcript.chatMessageId.isIn(visible.map((row) => row.id)),
              ))
            .get();
    final linkedIds = {
      for (final row in linked) row.read(transcript.chatMessageId),
    };
    final drafts = <SessionMessageDraft>[];
    for (final message in visible.reversed) {
      if (message.role == MessageRole.assistant) {
        final metadata = _runtimeMetadata(message.requestMetadata);
        final syncId = metadata?['agentRunSyncId'];
        final run = syncId is String
            ? await (_db.select(_db.agentRuns)..where(
                    (r) => r.syncId.equals(syncId) & r.isDeleted.equals(false),
                  ))
                  .getSingleOrNull()
            : null;
        if (metadata?['agentRuntimeVersion'] == 2 &&
            run?.assistantMessageId == message.id &&
            run?.conversationId == conversationId) {
          final owned =
              transcript.sessionId.equals(sessionId) &
              transcript.turnRunId.equals(run!.id) &
              transcript.role.equals('assistant') &
              (transcript.toolCallsJson.isNull() |
                  transcript.toolCallsJson.equals('[]'));
          final answer =
              await (_db.selectOnly(transcript)
                    ..addColumns([transcript.id])
                    ..where(owned)
                    ..limit(1))
                  .getSingleOrNull();
          if (answer != null) {
            // Link every proven original/copy segment without loading the
            // full transcript. Tool calls retain their original linkage.
            await (_db.update(transcript)..where((_) => owned)).write(
              AgentSessionMessagesCompanion(chatMessageId: Value(message.id)),
            );
            await _repairImportedAnswerCopies(
              sessionId,
              message.id,
              message.content,
            );
            continue;
          }
        }
        // Failed/streaming placeholders and notices are never answers.
        if (message.status != MessageStatus.sent ||
            message.content.trim().isEmpty) {
          continue;
        }
      }
      // An untranscribed voice message was never sent; neither is its caption.
      if (isUnsentVoiceMessage(message)) continue;
      if (linkedIds.contains(message.id)) continue;
      final scheduled =
          await (_db.selectOnly(_db.agentScheduledDeliveries)
                ..addColumns([_db.agentScheduledDeliveries.id])
                ..where(
                  _db.agentScheduledDeliveries.messageId.equals(message.id),
                )
                ..limit(1))
              .getSingleOrNull();
      // The pair belongs to the durable session writer, even while it waits
      // behind an active turn. Import must never replace it with one answer.
      if (scheduled != null) continue;
      drafts.add(
        SessionMessageDraft(
          role: message.role == MessageRole.user
              ? SessionRole.user
              : SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart(message.content)],
          chatMessageId: message.id,
          display: const SessionDisplayMetadata(
            extra: {'chatHistoryImported': true},
          ),
        ),
      );
    }
    if (drafts.isNotEmpty) await _insert(sessionId, drafts);
    AppLogger.instance.event(
      LogEvents.agentConversationHistoryObserved,
      fields: {
        'phase': LogValue.token('history_import'),
        'operationId': LogValue.count(sessionId),
        'count': LogValue.count(drafts.length),
        if (beforeMessageId != null)
          'beforeMessageId': LogValue.count(beforeMessageId),
      },
    );
    return drafts.length;
  });

  /// Decode only bounded candidates with an exact visible-answer link. Each
  /// frontier contains ids, so old tool histories and unrelated turns never
  /// enter the repair's heap or acquire deletion authority.
  Future<void> _repairImportedAnswerCopies(
    int sessionId,
    int visibleId,
    String visibleText,
  ) async {
    final table = _db.agentSessionMessages;
    final candidate =
        table.sessionId.equals(sessionId) &
        table.chatMessageId.equals(visibleId) &
        table.turnRunId.isNull() &
        table.role.equals('assistant') &
        table.kind.equals('normal') &
        (table.toolCallsJson.isNull() | table.toolCallsJson.equals('[]'));
    var afterId = 0;
    while (true) {
      final page =
          await (_db.select(table)
                ..where(
                  (_) =>
                      candidate &
                      table.copyOfId.isNull() &
                      table.id.isBiggerThanValue(afterId),
                )
                ..orderBy([(row) => OrderingTerm.asc(row.id)])
                ..limit(128))
              .get();
      if (page.isEmpty) return;
      afterId = page.last.id;
      final roots = [
        for (final row in page)
          if (_codec.decode(row).text == visibleText) row.id,
      ];
      if (roots.isEmpty) continue;
      await _deactivateImportedCopies(candidate, roots, visibleText);
    }
  }

  Future<void> _deactivateImportedCopies(
    Expression<bool> candidate,
    List<int> roots,
    String visibleText,
  ) async {
    final table = _db.agentSessionMessages;
    final visited = <int>{...roots};
    final frontier = <List<int>>[roots];
    while (frontier.isNotEmpty) {
      final parents = frontier.removeLast();
      await (_db.update(table)..where((row) => row.id.isIn(parents))).write(
        const AgentSessionMessagesCompanion(active: Value(false)),
      );
      var afterId = 0;
      while (true) {
        final children =
            await (_db.select(table)
                  ..where(
                    (_) =>
                        candidate &
                        table.copyOfId.isIn(parents) &
                        table.id.isBiggerThanValue(afterId),
                  )
                  ..orderBy([(row) => OrderingTerm.asc(row.id)])
                  ..limit(128))
                .get();
        if (children.isEmpty) break;
        afterId = children.last.id;
        final unseen = [
          for (final row in children)
            if (_codec.decode(row).text == visibleText && visited.add(row.id))
              row.id,
        ];
        if (unseen.isNotEmpty) frontier.add(unseen);
      }
    }
  }

  Map<String, Object?>? _runtimeMetadata(String? value) {
    if (value == null) return null;
    try {
      final decoded = jsonDecode(value);
      return decoded is Map ? decoded.cast<String, Object?>() : null;
      // log-hygiene: ignore malformed legacy metadata has no runtime authority;
      // the ordinary sent-history import handles its visible row conservatively.
    } on FormatException {
      return null;
    }
  }
}
