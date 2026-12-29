// SPDX-License-Identifier: MIT
part of '../hermes_conversation_store.dart';

typedef _DescriptorDiagnostics =
    void Function(LogEvent, {required Map<String, LogValue> fields})?;

Future<void> _refuseConversationDescriptor(
  HermesConversationSnapshotEntry entry,
  HermesConversationDescriptorCheck check,
  HermesConversationDescriptorQuarantine? quarantine,
) async {
  const error = HermesMessengerException(
    HermesMessengerFailure.inconsistentRemoteEvent,
  );
  if (quarantine == null) throw error;
  // A failing receipt must roll back the snapshot, never silently drain it.
  await quarantine(entry, check, error);
}

final class _DescriptorParents {
  const _DescriptorParents(this.db, this.diagnostics, this.reportedConflicts);

  final AppDatabase db;
  final _DescriptorDiagnostics diagnostics;

  /// Conversations whose parent conflict was already logged this session.
  final Set<int> reportedConflicts;

  // Descriptor identity and parent checks run before the revision shortcut so
  // replayed snapshots can repair rows saved before the parent bridge existed.
  // A mismatch on a descriptor that is not newer skips only that conversation:
  // replayed events carry the descriptor as it was when they were created.
  Future<bool> apply(
    HermesChannelBinding? existing,
    HermesConversationSnapshotEntry entry,
    HermesConversationDescriptorQuarantine? quarantine,
  ) async {
    if (existing == null) return true;
    final routeConflict =
        existing.rootChannelId != null &&
        (existing.rootChannelId != entry.address.rootChannelId ||
            existing.threadId != entry.threadId ||
            existing.legacyChannelId != entry.legacyChannelId);
    final parentConflict =
        entry.legacyChannelId == null &&
        existing.remoteParentKnown &&
        existing.remoteParentChannelId != null &&
        entry.parentConversationId != null &&
        existing.remoteParentChannelId != entry.parentConversationId;
    final stale = existing.remoteRevision >= entry.revision;
    if (existing.legacyChannelId != null &&
            existing.legacyChannelId != entry.legacyChannelId ||
        routeConflict ||
        parentConflict) {
      if (parentConflict) {
        recordParent(
          existing.conversationId,
          _ConversationParentResult.refusedConflict,
        );
      }
      if (stale) return false;
      await _refuseConversationDescriptor(
        entry,
        existing.legacyChannelId != null &&
                existing.legacyChannelId != entry.legacyChannelId
            ? HermesConversationDescriptorCheck.legacyId
            : HermesConversationDescriptorCheck.route,
        quarantine,
      );
      return false;
    }
    if (entry.legacyChannelId != null ||
        (stale && existing.rootChannelId == null) ||
        (stale && existing.remoteParentKnown) ||
        (existing.remoteParentKnown &&
            (entry.parentConversationId == null ||
                existing.remoteParentChannelId ==
                    entry.parentConversationId))) {
      return true;
    }
    // A descriptor older than the saved row never writes its parent: it can
    // name a parent the relay has since cleared.
    if (entry.revision < existing.remoteRevision) return true;
    await (db.update(
      db.hermesChannelBindings,
    )..where((t) => t.id.equals(existing.id))).write(
      HermesChannelBindingsCompanion(
        remoteParentKnown: const Value(true),
        remoteParentChannelId: Value(entry.parentConversationId),
      ),
    );
    recordParent(
      existing.conversationId,
      stale
          ? _ConversationParentResult.backfilled
          : _ConversationParentResult.set,
    );
    return true;
  }

  // The composition root installs the diagnostic sink; the kernel stays free
  // of a concrete logger, as for the other conversation-store diagnostics.
  void recordParent(int conversationId, _ConversationParentResult result) {
    final fields = {
      'conversationId': LogValue.count(conversationId),
      'result': LogValue.token(result.token),
    };
    // A refusal happened even when its snapshot rolls back; a saved parent is
    // reported only once the transaction that wrote it has committed. Each
    // conversation's conflict is logged once per session, not on every retry.
    if (result == _ConversationParentResult.refusedConflict) {
      if (!reportedConflicts.add(conversationId)) return;
      diagnostics?.call(LogEvents.chatHermesConversationParent, fields: fields);
      return;
    }
    HermesOutboxDiagnosticSink(
      diagnostics,
    ).afterCommit(db, LogEvents.chatHermesConversationParent, fields: fields);
  }

  // Content-free: enums, local row ids and flags only, never titles, thread
  // names, job ids or remote ids.
  Future<void> recordCreated(
    HermesGatewayAccount gateway,
    int conversationId,
    HermesConversationSnapshotEntry entry,
    HermesConversationRouteKind routeKind,
  ) async {
    if (diagnostics == null) return;
    final parentKnown = routeKind == HermesConversationRouteKind.thread;
    final parentId = entry.parentConversationId;
    final parentResolved =
        parentKnown &&
        parentId != null &&
        await (db.select(db.hermesChannelBindings)
                  ..where(
                    (t) =>
                        t.gatewayAccountId.equals(gateway.id) &
                        t.channelId.equals(parentId) &
                        t.remoteDeletedAt.isNull(),
                  )
                  ..limit(1))
                .getSingleOrNull() !=
            null;
    HermesOutboxDiagnosticSink(diagnostics).afterCommit(
      db,
      LogEvents.chatHermesConversationCreated,
      fields: {
        'conversationId': LogValue.count(conversationId),
        'gatewayAccountId': LogValue.count(gateway.id),
        'reason': LogValue.token(
          _ConversationCreatedReason.of(routeKind).token,
        ),
        'origin': LogValue.token(
          _ConversationCreatedOrigin.of(entry.origin).token,
        ),
        'routeKind': LogValue.token(switch (routeKind) {
          HermesConversationRouteKind.legacyUnresolved => 'legacy_unresolved',
          HermesConversationRouteKind.legacyRoot => 'legacy_root',
          HermesConversationRouteKind.legacyChild => 'legacy_child',
          HermesConversationRouteKind.thread => 'thread',
        }),
        'parentKnown': LogValue.flag(parentKnown),
        'parentResolved': LogValue.flag(parentResolved),
        'hasJobId': LogValue.flag(entry.jobId != null),
      },
    );
  }
}

enum _ConversationParentResult {
  set('set'),
  backfilled('backfilled'),
  refusedConflict('refused_conflict');

  const _ConversationParentResult(this.token);
  final String token;
}

enum _ConversationCreatedReason {
  descriptorRoot('conversation_descriptor_root'),
  descriptorThread('conversation_descriptor_thread'),
  descriptorLegacyChild('conversation_descriptor_legacy_child');

  const _ConversationCreatedReason(this.token);
  final String token;

  static _ConversationCreatedReason of(HermesConversationRouteKind kind) =>
      switch (kind) {
        HermesConversationRouteKind.thread => descriptorThread,
        HermesConversationRouteKind.legacyChild => descriptorLegacyChild,
        HermesConversationRouteKind.legacyRoot ||
        HermesConversationRouteKind.legacyUnresolved => descriptorRoot,
      };
}

// A fixed vocabulary so the raw origin column never reaches a log field.
// Descriptors carry only these four; other creation paths add their own
// values when they start reporting.
enum _ConversationCreatedOrigin {
  legacy('legacy'),
  user('user'),
  agentThread('agent_thread'),
  cron('cron');

  const _ConversationCreatedOrigin(this.token);
  final String token;

  static _ConversationCreatedOrigin of(HermesConversationOrigin origin) =>
      switch (origin) {
        HermesConversationOrigin.legacy => legacy,
        HermesConversationOrigin.user => user,
        HermesConversationOrigin.agentThread => agentThread,
        HermesConversationOrigin.cron => cron,
      };
}
