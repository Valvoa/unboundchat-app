// SPDX-License-Identifier: MIT
part of 'drift_session_store.dart';

extension _ScheduledDeliveries on DriftSessionStore {
  Future<void> _attachScheduledDeliveries(
    int sessionId, {
    bool reportWaiting = false,
  }) async {
    final queue = _db.agentScheduledDeliveries;
    final pendingId =
        await (_db.selectOnly(queue)
              ..addColumns([queue.id])
              ..where(
                queue.sessionId.equals(sessionId) & queue.attachedAt.isNull(),
              )
              ..limit(1))
            .getSingleOrNull();
    if (pendingId == null) return;
    final session = await getSession(sessionId);
    if (session == null) return;
    if (session.activeTurnRunId != null) {
      if (reportWaiting) _deliveryWaiting(sessionId, 'active_turn');
      return;
    }
    final table = _db.agentSessionMessages;
    final tail =
        await (_db.select(table)
              ..where(
                (row) =>
                    row.sessionId.equals(sessionId) &
                    row.active.equals(true) &
                    row.role.equals('assistant'),
              )
              ..orderBy([(row) => OrderingTerm.desc(row.seq)])
              ..limit(1))
            .getSingleOrNull();
    if (tail != null) {
      final calls = _codec.decode(tail).toolCalls;
      if (calls.isNotEmpty) {
        final results =
            await (_db.selectOnly(table)
                  ..addColumns([table.toolCallId])
                  ..where(
                    table.sessionId.equals(sessionId) &
                        table.active.equals(true) &
                        table.role.equals('tool') &
                        table.seq.isBiggerThanValue(tail.seq),
                  ))
                .get();
        final settled = results
            .map((row) => row.read(table.toolCallId))
            .toSet();
        if (calls.any((call) => !settled.contains(call.id))) {
          if (reportWaiting) _deliveryWaiting(sessionId, 'tool_results');
          return;
        }
      }
    }
    var attached = 0;
    // Page payloads so a long-idle chat does not load the queue into memory.
    while (true) {
      final pending =
          await (_db.select(queue)
                ..where(
                  (row) =>
                      row.sessionId.equals(sessionId) & row.attachedAt.isNull(),
                )
                ..orderBy([(row) => OrderingTerm.asc(row.id)])
                ..limit(128))
              .get();
      if (pending.isEmpty) break;
      for (final delivery in pending) {
        await _insert(sessionId, [
          SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.scheduledDelivery,
            content: [SessionTextPart(delivery.prompt)],
          ),
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.scheduledDelivery,
            content: [SessionTextPart(delivery.output)],
            chatMessageId: delivery.messageId,
          ),
        ]);
        await (_db.update(
          queue,
        )..where((row) => row.id.equals(delivery.id))).write(
          AgentScheduledDeliveriesCompanion(attachedAt: Value(_clock())),
        );
      }
      attached += pending.length;
    }
    if (attached > 0) {
      AppLogger.instance.event(
        LogEvents.agentConversationHistoryObserved,
        fields: {
          'operationId': LogValue.count(sessionId),
          'count': LogValue.count(attached),
          'phase': LogValue.token('scheduled_delivery_attached'),
        },
      );
    }
  }

  void _deliveryWaiting(int sessionId, String reason) {
    AppLogger.instance.event(
      LogEvents.agentConversationHistoryObserved,
      fields: {
        'operationId': LogValue.count(sessionId),
        'phase': LogValue.token('scheduled_delivery_waiting'),
        'reason': LogValue.token(reason),
      },
    );
  }
}
