// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../core/database/conversation_child_cleanup.dart';
import '../../../core/database/conversation_preferences_store.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../../services/icon_classifier/hermes_title_icons.dart';
import '../../../services/logging/log_event.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../hermes_conversation_address.dart';
import '../hermes_conversation_repository.dart';
import '../hermes_messenger.dart';
import '../hermes_native_control.dart';
import 'hermes_e2e_store.dart';
import 'hermes_outbox_action_diagnostics.dart';
import 'hermes_store_context.dart';
import 'src/hermes_conversation_store_hooks.dart';

part 'src/hermes_conversation_delete_authorization.dart';
part 'src/hermes_conversation_store_parent.dart';

/// Qualified recipient facts held by the existing relay session, never guessed.
final class HermesConversationGatewayAdmission {
  const HermesConversationGatewayAdmission({
    required this.deviceGeneration,
    required this.capabilityRevision,
    required this.rootChannelIds,
    this.archivedRootChannelIds = const [],
  });
  final String deviceGeneration;
  final int capabilityRevision;
  final List<String> rootChannelIds;
  final List<String> archivedRootChannelIds;
}

/// Stable content-free reasons for refusing an authenticated descriptor.
enum HermesConversationDescriptorCheck {
  gateway('gateway'),
  revision('revision'),
  deletedFields('deleted_fields'),
  route('route'),
  legacyId('legacy_id');

  const HermesConversationDescriptorCheck(this.token);
  final String token;
}

/// Records one refusal before the authenticated snapshot can be drained.
typedef HermesConversationDescriptorQuarantine =
    Future<void> Function(
      HermesConversationSnapshotEntry entry,
      HermesConversationDescriptorCheck check,
      HermesMessengerException error,
    );

/// A saved request, never evidence that the agent switched its actual model.
final class HermesRequestedModel {
  const HermesRequestedModel({
    required this.modelId,
    required this.providerId,
    required this.clientMessageId,
  });
  final String modelId;
  final String? providerId;
  final String clientMessageId;
}

/// Owns conversation admission, route identity, tombstones and durable mutations.
final class HermesConversationStore {
  HermesConversationStore(this._context, this._e2eStore, this._hooks);

  final HermesStoreContext _context;
  final HermesE2eStore _e2eStore;
  final HermesConversationStoreHooks _hooks;
  final Map<String, HermesConversationGatewayAdmission>
  _conversationAdmissions = {};
  final deleteAdmissions = HermesDeleteAdmissions();
  // Readiness can drop dispatch consent while a save still owns validation.
  final _unvalidatedDeleteSaves = <(String, int), HermesGuardedDeleteWrite>{};
  AppDatabase get _db => _context.db;
  HermesAccountAuthority get _accountAuthority => _context.accountAuthority;
  DateTime Function() get _now => _context.now;
  HermesTitleIcons get _titleIcons => _context.titleIcons;
  final _reportedParentConflicts = <int>{};
  _DescriptorParents get _descriptorParents =>
      _DescriptorParents(_db, historyDiagnostics, _reportedParentConflicts);
  Future<Conversation> _requireHermesConversation(
    int id, {
    bool allowDeleted = false,
  }) => _context.requireHermesConversation(id, allowDeleted: allowDeleted);
  Future<T> _durableQueue<T>(Future<T> Function() action) =>
      _context.durableQueue(action);
  void Function(String) get _validateDisplayName => _hooks.validateDisplayName;
  Value<String?> Function(String) get _engineSnapshotSettings =>
      _e2eStore.engineSnapshotSettings;
  Future<({HermesChannelBinding binding, HermesGatewayAccount gateway})>
  requireChannelBinding(int conversationId) async {
    final bound = await _findChannelBinding(conversationId);
    if (bound == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.channelNotFound,
      );
    }
    return bound;
  }

  Future<({HermesChannelBinding binding, HermesGatewayAccount gateway})?>
  _findChannelBinding(int conversationId) async {
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final row = await (_db.select(channels).join(
      [innerJoin(gateways, gateways.id.equalsExp(channels.gatewayAccountId))],
    )..where(channels.conversationId.equals(conversationId))).getSingleOrNull();
    return row == null
        ? null
        : (binding: row.readTable(channels), gateway: row.readTable(gateways));
  }

  Future<HermesQueuedText> Function({
    required int conversationId,
    required String text,
    String? stableClientMessageId,
  })
  get _queueLocalMessage => _hooks.queueLocalMessage;
  void Function(LogEvent, {required Map<String, LogValue> fields})?
  get historyDiagnostics => _hooks.historyDiagnostics();

  bool hasUsableConversationRoot(String gatewayId) =>
      _conversationAdmissions[gatewayId]?.rootChannelIds.isNotEmpty == true;

  Future<HermesConversationResult<HermesConversationDraft>>
  createWithFirstMessage(
    String gatewayId,
    Future<void> Function(int conversationId) queueFirstMessage,
  ) => _db.transaction(() async {
    final result = await createDraft(gatewayId);
    if (result.value != null) {
      await queueFirstMessage(result.value!.localConversationId);
    }
    return result;
  });

  Future<void> renameConversationLocally(int conversationId, String title) {
    _validateDisplayName(title);
    return _db.transaction(() async {
      await _requireHermesConversation(conversationId);
      await (_db.update(
        _db.conversations,
      )..where((table) => table.id.equals(conversationId))).write(
        ConversationsCompanion(
          title: Value(title),
          pendingSync: const Value(false),
        ),
      );
      _titleIcons.schedule(conversationId, title);
    });
  }

  Future<HermesConversationResult<HermesConversationDraft>> createDraft(
    String gatewayId,
  ) => _db.transaction(() async {
    _accountAuthority.requireFreshMessageAdmission();
    final admission = _conversationAdmissions[gatewayId];
    if (admission == null || admission.rootChannelIds.isEmpty) {
      return const HermesConversationResult.rejected(
        'conversation_threads_unavailable',
      );
    }
    final gateway = await (_db.select(
      _db.hermesGatewayAccounts,
    )..where((t) => t.gatewayId.equals(gatewayId))).getSingleOrNull();
    if (gateway == null ||
        gateway.restoredAwaitingRecipient ||
        gateway.recoveryState != HermesRecoveryState.normal ||
        gateway.deviceGeneration != admission.deviceGeneration ||
        gateway.availability != HermesGatewayAvailability.available) {
      return const HermesConversationResult.rejected(
        'conversation_unavailable',
      );
    }
    final remoteId = const Uuid().v4();
    final now = _now();
    final id = await _db
        .into(_db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: '',
            agentSettings: _engineSnapshotSettings(gatewayId),
            kind: const Value(ConversationKind.hermesRelay),
            createdAt: Value(now),
            updatedAt: Value(now),
          ),
        );
    final root = admission.rootChannelIds.first;
    await _db
        .into(_db.hermesChannelBindings)
        .insert(
          HermesChannelBindingsCompanion.insert(
            gatewayAccountId: gateway.id,
            conversationId: id,
            channelId: remoteId,
            displayName: '',
            rootChannelId: Value(root),
            threadId: Value(remoteId),
            routeKind: const Value(HermesConversationRouteKind.thread),
            origin: const Value('user'),
            availability: const Value(HermesChannelAvailability.available),
            createdAt: Value(now),
            updatedAt: Value(now),
          ),
        );
    return HermesConversationResult.accepted(
      HermesConversationDraft(
        localConversationId: id,
        address: HermesConversationAddress(
          gatewayId: gatewayId,
          rootChannelId: root,
          remoteConversationId: remoteId,
        ),
      ),
    );
  });

  Future<HermesConversationResult<HermesConversationAddress>> loadAddress(
    int id,
  ) async {
    await _requireHermesConversation(id);
    final bound = await requireChannelBinding(id);
    if (bound.binding.origin == 'history_import') {
      await conversationSendBlocked(id);
      return const HermesConversationResult.rejected(
        'conversation_route_unresolved',
        stage: HermesConversationRefusalStage.addressLoad,
        routeCondition: HermesConversationRouteCondition.historyImport,
      );
    }
    final missingRoot = bound.binding.rootChannelId == null;
    final legacyUnresolved =
        bound.binding.routeKind == HermesConversationRouteKind.legacyUnresolved;
    if (missingRoot || legacyUnresolved) {
      return HermesConversationResult.rejected(
        'conversation_route_unresolved',
        stage: HermesConversationRefusalStage.addressLoad,
        routeCondition: switch ((missingRoot, legacyUnresolved)) {
          (true, true) =>
            HermesConversationRouteCondition.missingRootAndLegacyUnresolved,
          (true, false) =>
            HermesConversationRouteCondition.missingRootChannelId,
          _ => HermesConversationRouteCondition.legacyUnresolved,
        },
      );
    }
    if (await conversationSendBlocked(id)) {
      return const HermesConversationResult.rejected(
        'conversation_deleting',
        stage: HermesConversationRefusalStage.addressLoad,
      );
    }
    return HermesConversationResult.accepted(
      HermesConversationAddress(
        gatewayId: bound.gateway.gatewayId,
        rootChannelId: bound.binding.rootChannelId!,
        remoteConversationId: bound.binding.channelId,
      ),
    );
  }

  Future<bool> conversationSendBlocked(
    int id, {
    bool isolateHistoryDiagnostic = false,
  }) async {
    final binding = await (_db.select(
      _db.hermesChannelBindings,
    )..where((t) => t.conversationId.equals(id))).getSingleOrNull();
    if (binding?.origin == 'history_import') {
      final fields = {
        'errorRuntimeType': LogValue.errorType(StateError('history_read_only')),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      };
      final sink = isolateHistoryDiagnostic
          ? _e2eStore.historyDiagnostics
          : null;
      if (sink != null) {
        HermesOutboxDiagnosticSink(
          sink,
        ).event(LogEvents.apiHistoryImportBlocked, fields: fields);
      } else {
        _e2eStore.recordHistory(
          LogEvents.apiHistoryImportBlocked,
          fields: fields,
        );
      }
      return true;
    }
    if (binding?.remoteDeletedAt != null) return true;
    final pending =
        await (_db.select(_db.hermesConversationMutations)
              ..where(
                (t) =>
                    t.conversationId.equals(id) &
                    t.kind.equals('delete') &
                    t.lastOutcome.isIn(['pending', 'unknown']),
              )
              ..limit(1))
            .getSingleOrNull();
    return pending != null;
  }

  // Creation and parent observations publish only after the snapshot commits.
  Future<HermesConversationResult<void>> applyConversationSnapshot(
    HermesConversationSnapshot snapshot, {
    required bool complete,
    HermesConversationDescriptorQuarantine? quarantine,
  }) => withHermesOutboxCommit(
    _db,
    () => _applyConversationSnapshotTransaction(
      snapshot,
      complete: complete,
      quarantine: quarantine,
    ),
  );

  Future<HermesConversationResult<void>> _applyConversationSnapshotTransaction(
    HermesConversationSnapshot snapshot, {
    required bool complete,
    HermesConversationDescriptorQuarantine? quarantine,
  }) => _db.transaction(() async {
    final gateway = await (_db.select(
      _db.hermesGatewayAccounts,
    )..where((t) => t.gatewayId.equals(snapshot.gatewayId))).getSingleOrNull();
    final admission = _conversationAdmissions[snapshot.gatewayId];
    if (gateway == null ||
        admission == null ||
        gateway.deviceGeneration != snapshot.deviceGeneration ||
        admission.deviceGeneration != snapshot.deviceGeneration ||
        admission.capabilityRevision != snapshot.capabilityRevision) {
      return const HermesConversationResult.rejected(
        'conversation_epoch_changed',
      );
    }
    final ids = <String>{};
    for (final entry in snapshot.conversations) {
      if (!ids.add(entry.address.remoteConversationId)) {
        await _refuseConversationDescriptor(
          entry,
          HermesConversationDescriptorCheck.route,
          quarantine,
        );
        continue;
      }
      await applyConversationDescriptor(gateway, entry, quarantine: quarantine);
    }
    if (complete &&
        snapshot.topologyRevision >= gateway.conversationTopologyRevision) {
      final missing =
          await (_db.select(_db.hermesChannelBindings)..where(
                (t) =>
                    t.gatewayAccountId.equals(gateway.id) &
                    t.remoteDeletedAt.isNull(),
              ))
              .get();
      for (final row in missing) {
        final root = row.rootChannelId;
        final availability = root == null
            ? HermesChannelAvailability.unknown
            : row.remoteRevision > 0 && !ids.contains(row.channelId)
            ? HermesChannelAvailability.missing
            : admission.rootChannelIds.contains(root)
            ? HermesChannelAvailability.available
            : admission.archivedRootChannelIds.contains(root)
            ? HermesChannelAvailability.archived
            : HermesChannelAvailability.missing;
        await (_db.update(
          _db.hermesChannelBindings,
        )..where((t) => t.id.equals(row.id))).write(
          HermesChannelBindingsCompanion(availability: Value(availability)),
        );
      }
      await (_db.update(
        _db.hermesGatewayAccounts,
      )..where((t) => t.id.equals(gateway.id))).write(
        HermesGatewayAccountsCompanion(
          conversationTopologyRevision: Value(snapshot.topologyRevision),
        ),
      );
    }
    return const HermesConversationResult.accepted(null);
  });

  Future<void> applyConversationDescriptor(
    HermesGatewayAccount gateway,
    HermesConversationSnapshotEntry entry, {
    HermesConversationDescriptorQuarantine? quarantine,
    bool reconcileMutations = true,
  }) async {
    final address = entry.address;
    final check = address.gatewayId != gateway.gatewayId
        ? HermesConversationDescriptorCheck.gateway
        : entry.revision < 1
        ? HermesConversationDescriptorCheck.revision
        : entry.deleted && (entry.title != null || entry.jobId != null)
        ? HermesConversationDescriptorCheck.deletedFields
        : entry.threadId == null && entry.legacyChannelId == null
        ? HermesConversationDescriptorCheck.route
        : entry.legacyChannelId != null &&
              entry.legacyChannelId != address.remoteConversationId
        ? HermesConversationDescriptorCheck.legacyId
        : null;
    if (check != null) {
      return _refuseConversationDescriptor(entry, check, quarantine);
    }
    final existing =
        await (_db.select(_db.hermesChannelBindings)..where(
              (t) =>
                  t.gatewayAccountId.equals(gateway.id) &
                  t.channelId.equals(address.remoteConversationId),
            ))
            .getSingleOrNull();
    if (existing?.remoteDeletedAt != null) return;
    if (!await _descriptorParents.apply(existing, entry, quarantine)) return;
    if (existing != null && existing.remoteRevision >= entry.revision) return;
    final title = entry.title ?? '';
    final previousTitle = existing == null
        ? null
        : (await (_db.select(_db.conversations)
                    ..where((t) => t.id.equals(existing.conversationId)))
                  .getSingleOrNull())
              ?.title;
    final id =
        existing?.conversationId ??
        await _db
            .into(_db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: title,
                agentSettings: _engineSnapshotSettings(gateway.gatewayId),
                kind: const Value(ConversationKind.hermesRelay),
                createdAt: Value(entry.createdAt),
                updatedAt: Value(entry.updatedAt),
              ),
            );
    final routeKind = entry.legacyChannelId == null
        ? HermesConversationRouteKind.thread
        : entry.threadId == null
        ? HermesConversationRouteKind.legacyRoot
        : HermesConversationRouteKind.legacyChild;
    final admission = _conversationAdmissions[gateway.gatewayId];
    final rootAvailability =
        admission?.rootChannelIds.contains(address.rootChannelId) == true
        ? HermesChannelAvailability.available
        : admission?.archivedRootChannelIds.contains(address.rootChannelId) ==
              true
        ? HermesChannelAvailability.archived
        : HermesChannelAvailability.unknown;
    final update = HermesChannelBindingsCompanion(
      rootChannelId: Value(address.rootChannelId),
      threadId: Value(entry.threadId),
      legacyChannelId: Value(entry.legacyChannelId),
      routeKind: Value(routeKind),
      remoteParentKnown:
          existing == null && routeKind == HermesConversationRouteKind.thread
          ? const Value(true)
          : const Value.absent(),
      remoteParentChannelId:
          existing == null && routeKind == HermesConversationRouteKind.thread
          ? Value(entry.parentConversationId)
          : const Value.absent(),
      displayName: Value(title),
      origin: Value(
        entry.origin == HermesConversationOrigin.agentThread
            ? 'agent_thread'
            : entry.origin.name,
      ),
      jobId: Value(entry.jobId),
      remoteRevision: Value(entry.revision),
      remoteDeletedAt: Value(entry.deleted ? entry.updatedAt : null),
      requestedModelId: entry.deleted
          ? const Value(null)
          : const Value.absent(),
      requestedProviderId: entry.deleted
          ? const Value(null)
          : const Value.absent(),
      requestedModelMessageId: entry.deleted
          ? const Value(null)
          : const Value.absent(),
      availability: Value(
        entry.deleted ? HermesChannelAvailability.missing : rootAvailability,
      ),
      updatedAt: Value(entry.updatedAt),
    );
    if (existing == null) {
      await _db
          .into(_db.hermesChannelBindings)
          .insert(
            update.copyWith(
              gatewayAccountId: Value(gateway.id),
              conversationId: Value(id),
              channelId: Value(address.remoteConversationId),
              createdAt: Value(entry.createdAt),
            ),
          );
    } else {
      await (_db.update(
        _db.hermesChannelBindings,
      )..where((t) => t.id.equals(existing.id))).write(update);
    }
    if (existing == null) {
      await _descriptorParents.recordCreated(gateway, id, entry, routeKind);
      if (routeKind == HermesConversationRouteKind.thread) {
        _descriptorParents.recordParent(id, _ConversationParentResult.set);
      }
    }
    await (_db.update(_db.conversations)..where((t) => t.id.equals(id))).write(
      ConversationsCompanion(
        title: Value(title),
        pendingSync: const Value(false),
      ),
    );
    await ConversationPreferencesStore(_db).apply(id);
    if (!entry.deleted && reconcileMutations) {
      await _reconcileConversationTitle(id, entry);
    }
    if (!entry.deleted && previousTitle != title) {
      _titleIcons.schedule(id, title);
    }
    if (entry.deleted) {
      await deleteConversationLocally(id);
      await _db.customUpdate(
        "UPDATE hermes_conversation_mutations SET payload='{}',attempt_fence=attempt_fence+1,"
        "stage='submitted',last_outcome=CASE WHEN kind='delete' THEN 'accepted' "
        "WHEN last_outcome IN ('pending','unknown') THEN 'rejected' ELSE last_outcome END "
        "WHERE conversation_id=?",
        variables: [Variable(id)],
        updates: {_db.hermesConversationMutations},
      );
      await (_db.update(_db.hermesConversationMutations)..where(
            (t) => t.conversationId.equals(id) & t.kind.equals('delete'),
          ))
          .write(
            const HermesConversationMutationsCompanion(
              stage: Value('submitted'),
              lastOutcome: Value('accepted'),
            ),
          );
    }
  }

  Future<HermesConversationResult<HermesConversationMutation>>
  persistConversationMutation(
    int id, {
    required String kind,
    String? title,
    bool Function()? canWrite,
    HermesDeleteExpectation? expected,
    bool allowLocalDraft = false,
  }) async {
    final HermesConversationResult<HermesConversationMutation> result;
    HermesGuardedDeleteWrite? write;
    var wake = false;
    var validated = false;
    final elapsed = expected == null ? null : (Stopwatch()..start());
    try {
      result = await _persistConversationMutationTransaction(
        id,
        kind: kind,
        title: title,
        canWrite: canWrite,
        expected: expected,
        allowLocalDraft: allowLocalDraft,
        reserve: (reservation) {
          write = reservation;
          _unvalidatedDeleteSaves[(
                reservation.actionId,
                reservation.savedFence,
              )] =
              reservation;
          deleteAdmissions.reserveWrite(reservation);
        },
      );
      final reservation = write;
      if (reservation != null) {
        // A storage error during validation still leaves the restart/drain
        // refusal path available for a committed row.
        wake = true;
        final settled = await _validateCommittedDelete(
          this,
          id,
          reservation,
          elapsed!,
        );
        if (settled != null) {
          wake = false;
          return settled;
        }
        validated = true;
      }
      // log-hygiene: ignore the caller reports the typed refusal after rollback.
    } on _DeleteWriteInvalidated catch (error) {
      return error.refusal;
    } finally {
      final reservation = write;
      if (reservation != null) {
        final key = (reservation.actionId, reservation.savedFence);
        if (identical(_unvalidatedDeleteSaves[key], reservation)) {
          _unvalidatedDeleteSaves.remove(key);
        }
        if (!validated) deleteAdmissions.forgetWrite(reservation);
        if (wake) {
          deleteAdmissions.notifyCommittedWrite(reservation);
        }
      }
    }
    if (kind == 'delete' &&
        result.outcome == HermesConversationOutcome.accepted &&
        result.value?.expectedRevision == 0) {
      // The list action owns started/terminal/error reporting. Publish the
      // local proof only after its outer tombstone transaction commits.
      historyDiagnostics?.call(
        LogEvents.apiHermesPathObserved,
        fields: {
          'operation': LogValue.token('conversation_delete'),
          'state': LogValue.token('unattempted_draft_deleted'),
          'conversationId': LogValue.count(id),
        },
      );
    }
    return result;
  }

  Future<HermesConversationResult<HermesConversationMutation>>
  _persistConversationMutationTransaction(
    int id, {
    required String kind,
    String? title,
    bool Function()? canWrite,
    HermesDeleteExpectation? expected,
    required bool allowLocalDraft,
    required void Function(HermesGuardedDeleteWrite) reserve,
  }) => _db.transaction(() async {
    _accountAuthority.requireFreshMessageAdmission();
    if (kind == 'rename' && await conversationSendBlocked(id)) {
      return const HermesConversationResult.rejected(
        'conversation_deleting',
        stage: HermesConversationRefusalStage.addressLoad,
      );
    }
    final existing =
        await (_db.select(_db.hermesConversationMutations)
              ..where(
                (t) =>
                    t.conversationId.equals(id) &
                    t.kind.equals(kind) &
                    t.lastOutcome.isIn(['pending', 'unknown']),
              )
              ..limit(1))
            .getSingleOrNull();
    if (existing != null) {
      final payload = jsonDecode(existing.payload) as Map<String, dynamic>;
      payload.remove(hermesDeleteFenceRequired);
      if (jsonEncode(payload) != jsonEncode({'title': title})) {
        return const HermesConversationResult.rejected(
          'conversation_mutation_pending',
          stage: HermesConversationRefusalStage.existingMutation,
        );
      }
      return _persistExistingMutation(
        existing,
        canWrite: canWrite,
        expected: expected,
        reserve: reserve,
      );
    }
    if (kind == 'delete' &&
        (await requireChannelBinding(id)).binding.remoteRevision < 1) {
      final bound = await requireChannelBinding(id);
      if (expected != null && !allowLocalDraft) {
        return const HermesConversationResult.rejected(
          'conversation_not_confirmed',
          stage: HermesConversationRefusalStage.draftProof,
        );
      }
      return _deleteUnattemptedConversationDraft(
        bound.binding,
        bound.gateway,
        canWrite: canWrite,
      );
    }
    final address = await loadAddress(id);
    if (address.outcome != HermesConversationOutcome.accepted) {
      return HermesConversationResult.rejected(
        address.code!,
        stage: address.stage,
        routeCondition: address.routeCondition,
      );
    }
    final admission = _conversationAdmissions[address.value!.gatewayId];
    if (admission == null) return hermesDeleteAdmissionRefusal;
    if (kind == 'rename') {
      if (title == null) {
        return const HermesConversationResult.rejected(
          'conversation_title_required',
        );
      }
      try {
        HermesNativeCommandBuilder.rename(title);
        // log-hygiene: ignore the typed feature result exposes this validation rejection.
      } on ArgumentError {
        return const HermesConversationResult.rejected(
          'conversation_title_invalid',
        );
      }
    }
    final bound = await requireChannelBinding(id);
    final mutation = HermesConversationMutation(
      localConversationId: id,
      clientActionId: const Uuid().v4(),
      expectedRevision: bound.binding.remoteRevision,
    );
    if (kind == 'delete') {
      if (!identical(
        admission,
        _conversationAdmissions[address.value!.gatewayId],
      )) {
        return hermesDeleteAdmissionRefusal;
      }
      final refusal = _deleteWriteRefusal(this, bound, canWrite, expected);
      if (refusal != null) return refusal;
    }
    if (expected != null) {
      reserve(
        HermesGuardedDeleteWrite(
          actionId: mutation.clientActionId,
          savedFence: 1,
          expected: expected,
          canWrite: canWrite,
        ),
      );
    }
    await _db
        .into(_db.hermesConversationMutations)
        .insert(
          HermesConversationMutationsCompanion.insert(
            clientActionId: mutation.clientActionId,
            conversationId: id,
            kind: kind,
            expectedRevision: mutation.expectedRevision,
            attemptFence: Value(expected == null ? 0 : 1),
            payload: jsonEncode({
              'title': title,
              if (expected != null) hermesDeleteFenceRequired: true,
            }),
          ),
        );
    if (kind == 'delete') {
      _completeDeleteWrite(this, bound, canWrite, expected);
    }
    return HermesConversationResult.pending(mutation);
  });

  Future<HermesConversationResult<HermesConversationMutation>>
  _persistExistingMutation(
    HermesConversationMutationData existing, {
    required bool Function()? canWrite,
    required HermesDeleteExpectation? expected,
    required void Function(HermesGuardedDeleteWrite) reserve,
  }) async {
    if (existing.restoreQuarantined || expected != null) {
      final bound = await requireChannelBinding(existing.conversationId);
      if (existing.restoreQuarantined &&
          (bound.gateway.restoredAwaitingRecipient ||
              !_conversationAdmissions.containsKey(bound.gateway.gatewayId))) {
        return expected == null
            ? const HermesConversationResult.unknown()
            : hermesDeleteAdmissionRefusal;
      }
      final refusal = _deleteWriteRefusal(this, bound, canWrite, expected);
      if (refusal != null) return refusal;
      final nextFence = existing.attemptFence + 1;
      if (expected != null) {
        reserve(
          HermesGuardedDeleteWrite(
            actionId: existing.clientActionId,
            savedFence: nextFence,
            expected: expected,
            canWrite: canWrite,
          ),
        );
      }
      await (_db.update(
        _db.hermesConversationMutations,
      )..where((t) => t.clientActionId.equals(existing.clientActionId))).write(
        HermesConversationMutationsCompanion(
          restoreQuarantined: const Value(false),
          lastOutcome: expected == null
              ? const Value('pending')
              : const Value.absent(),
          attemptFence: Value(nextFence),
          payload: expected == null
              ? const Value.absent()
              : Value(
                  jsonEncode({'title': null, hermesDeleteFenceRequired: true}),
                ),
        ),
      );
      if (existing.kind == 'delete') {
        _completeDeleteWrite(this, bound, canWrite, expected);
      }
    } else if (canWrite?.call() == false) {
      return hermesDeleteAdmissionRefusal;
    }
    return HermesConversationResult.pending(_mutationIdentity(existing));
  }

  HermesConversationMutation _mutationIdentity(
    HermesConversationMutationData row,
  ) => HermesConversationMutation(
    localConversationId: row.conversationId,
    clientActionId: row.clientActionId,
    expectedRevision: row.expectedRevision,
  );

  void setConversationAdmission(
    String gatewayId,
    HermesConversationGatewayAdmission? admission, {
    bool complete = true,
  }) {
    if (admission == null) {
      _conversationAdmissions.remove(gatewayId);
    } else {
      final previous = _conversationAdmissions[gatewayId];
      _conversationAdmissions[gatewayId] =
          !complete &&
              previous != null &&
              previous.deviceGeneration == admission.deviceGeneration &&
              previous.capabilityRevision == admission.capabilityRevision
          ? HermesConversationGatewayAdmission(
              deviceGeneration: admission.deviceGeneration,
              capabilityRevision: admission.capabilityRevision,
              rootChannelIds: {
                ...previous.rootChannelIds,
                ...admission.rootChannelIds,
              }.toList(),
              archivedRootChannelIds: admission.archivedRootChannelIds,
            )
          : admission;
    }
  }

  /// Called inside the mutation transaction so proof, receipt and tombstone
  /// cannot race a dispatcher claim or partially acknowledge a failed erasure.
  Future<HermesConversationResult<HermesConversationMutation>>
  _deleteUnattemptedConversationDraft(
    HermesChannelBinding channel,
    HermesGatewayAccount gateway, {
    bool Function()? canWrite,
  }) async {
    if (channel.remoteDeletedAt != null) {
      final receipt =
          await (_db.select(_db.hermesConversationMutations)
                ..where(
                  (t) =>
                      t.conversationId.equals(channel.conversationId) &
                      t.kind.equals('delete') &
                      t.expectedRevision.equals(0) &
                      t.lastOutcome.equals('accepted'),
                )
                ..limit(1))
              .getSingleOrNull();
      if (receipt != null) {
        return HermesConversationResult.accepted(_mutationIdentity(receipt));
      }
    }
    if (!await _isUnattemptedConversationDraft(channel, gateway)) {
      // A missing descriptor cannot authorize erasing an uncertain send.
      return const HermesConversationResult.rejected(
        'conversation_not_confirmed',
        stage: HermesConversationRefusalStage.draftProof,
      );
    }
    if (canWrite?.call() == false) return hermesDeleteAdmissionRefusal;
    final mutation = HermesConversationMutation(
      localConversationId: channel.conversationId,
      clientActionId: const Uuid().v4(),
      expectedRevision: 0,
    );
    await _db
        .into(_db.hermesConversationMutations)
        .insert(
          HermesConversationMutationsCompanion.insert(
            clientActionId: mutation.clientActionId,
            conversationId: channel.conversationId,
            kind: 'delete',
            expectedRevision: 0,
            payload: '{}',
            stage: const Value('submitted'),
            lastOutcome: const Value('accepted'),
          ),
        );
    await deleteConversationLocally(channel.conversationId);
    if (canWrite?.call() == false) {
      throw const _DeleteWriteInvalidated(hermesDeleteAdmissionRefusal);
    }
    return HermesConversationResult.accepted(mutation);
  }

  /// Absence of a descriptor alone says nothing about remote admission. Every
  /// saved message must still have its original, unattempted local queue row,
  /// and the first message must retain the user's durable cancellation receipt.
  /// The first binding must be a valid outbox action for this conversation.
  /// Every binding on the channel must refer to a message in this conversation.
  /// A fresh queued conversation still requires remote confirmation to delete.
  /// Fences exclude released claims and restored rows whose timestamps alone
  /// no longer prove that this installation never dispatched the message.
  Future<bool> _isUnattemptedConversationDraft(
    HermesChannelBinding channel,
    HermesGatewayAccount gateway,
  ) async {
    if (channel.routeKind != HermesConversationRouteKind.thread ||
        channel.origin != 'user' ||
        channel.remoteRevision != 0 ||
        channel.lastAppliedSequence != 0 ||
        channel.remoteDeletedAt != null ||
        gateway.restoredAwaitingRecipient) {
      return false;
    }
    final proof = await _db
        .customSelect(
          'SELECT EXISTS(SELECT 1 FROM messages WHERE conversation_id=?) '
          'AND COALESCE((SELECT '
          "o.state='cancelled' AND o.reason_code='userCancelled' AND "
          "m.conversation_id=? AND m.is_deleted=0 AND m.role='user' AND "
          "b.author='user' AND b.direction='outbound' AND "
          'b.client_message_id IS NOT NULL '
          'FROM hermes_message_bindings b '
          'JOIN hermes_outbox_items o ON o.message_binding_id=b.id '
          'LEFT JOIN messages m ON m.id=b.local_message_id '
          'WHERE b.channel_binding_id=? ORDER BY b.id LIMIT 1),0) '
          'AND NOT EXISTS('
          'SELECT 1 FROM messages m '
          'LEFT JOIN hermes_message_bindings b ON b.local_message_id=m.id '
          'AND b.channel_binding_id=? '
          'LEFT JOIN hermes_outbox_items o ON o.message_binding_id=b.id '
          'WHERE m.conversation_id=? AND ('
          "m.role!='user' OR m.request_metadata IS NOT NULL OR "
          "b.id IS NULL OR b.author!='user' OR b.direction!='outbound' OR "
          'b.client_message_id IS NULL OR b.relay_message_id IS NOT NULL OR '
          'b.event_id IS NOT NULL OR b.sequence IS NOT NULL OR '
          'b.relay_created_at_ms IS NOT NULL OR '
          "o.id IS NULL OR o.state NOT IN ('queued','cancelled') OR "
          "(o.state='queued' AND o.attempt_fence!=0) OR "
          "(o.state='cancelled' AND o.attempt_fence!=1) OR "
          'o.retry_count!=0 OR o.first_attempt_at IS NOT NULL OR '
          'o.last_attempt_at IS NOT NULL OR o.next_attempt_at IS NOT NULL)) '
          'AND NOT EXISTS(SELECT 1 FROM hermes_message_bindings b '
          'LEFT JOIN messages m ON m.id=b.local_message_id '
          'WHERE b.channel_binding_id=? AND '
          '(m.id IS NULL OR m.conversation_id!=?)) '
          'AND NOT EXISTS(SELECT 1 FROM hermes_message_media WHERE '
          "channel_binding_id=? AND (role!='upload' OR "
          'remote_action_started_at IS NOT NULL OR restore_quarantined=1)) '
          'AND NOT EXISTS(SELECT 1 FROM hermes_conversation_mutations WHERE '
          'conversation_id=? AND (attempt_fence>0 OR restore_quarantined=1)) '
          'AS purely_local',
          variables: [
            Variable(channel.conversationId),
            Variable(channel.conversationId),
            Variable(channel.id),
            Variable(channel.id),
            Variable(channel.conversationId),
            Variable(channel.id),
            Variable(channel.conversationId),
            Variable(channel.id),
            Variable(channel.conversationId),
          ],
          readsFrom: {
            _db.messages,
            _db.hermesMessageBindings,
            _db.hermesOutboxItems,
            _db.hermesMessageMedia,
            _db.hermesConversationMutations,
          },
        )
        .getSingle();
    return proof.read<bool>('purely_local');
  }

  /// Only a missing route permits deletion without remote confirmation.
  Future<String?> conversationDeleteRemoteBlockCode(
    int id, {
    String? legacyRecipientId,
  }) async {
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final row = await (_db.select(channels).join([
      innerJoin(gateways, gateways.id.equalsExp(channels.gatewayAccountId)),
    ])..where(channels.conversationId.equals(id))).getSingleOrNull();
    if (row == null) return AppErrorCode.hermesDeleteBindingMissing;
    final gateway = row.readTable(gateways);
    final binding = row.readTable(channels);
    final admission = _conversationAdmissions[gateway.gatewayId];
    final currentAdmission =
        admission != null &&
        admission.deviceGeneration == gateway.deviceGeneration;
    // SQL history survives erasure of an E2E pin. Its connector-issued
    // recipient is not this installation's legacy recipient. Neither gateway
    // availability nor a different agent's new pin proves this route is live.
    final durable =
        binding.remoteRevision > 0 ||
        binding.routeKind == HermesConversationRouteKind.thread;
    if (durable &&
        legacyRecipientId != null &&
        !gateway.restoredAwaitingRecipient &&
        !currentAdmission &&
        gateway.localDeviceId != legacyRecipientId) {
      return AppErrorCode.hermesDeleteBindingMissing;
    }
    return null;
  }

  /// Collection is unnecessary for text-only deletion and never opens a vault.
  Future<bool> hasUnreferencedMedia() async =>
      (await _db
              .customSelect(
                'SELECT EXISTS(SELECT 1 FROM hermes_media_assets a WHERE NOT EXISTS '
                '(SELECT 1 FROM hermes_message_media m WHERE m.asset_id=a.asset_id)) AS present',
                readsFrom: {_db.hermesMediaAssets, _db.hermesMessageMedia},
              )
              .getSingle())
          .read<bool>('present');

  Future<void> deleteConversationLocally(int conversationId) {
    return _db.transaction(() async {
      final conversation = await _requireHermesConversation(
        conversationId,
        allowDeleted: true,
      );
      if (conversation.isDeleted) return;
      final channel =
          await (_db.select(_db.hermesChannelBindings)
                ..where((table) => table.conversationId.equals(conversationId)))
              .getSingleOrNull();
      if (channel != null) {
        final bindingIds = _db.selectOnly(_db.hermesMessageBindings)
          ..addColumns([_db.hermesMessageBindings.id])
          ..where(
            _db.hermesMessageBindings.channelBindingId.equals(channel.id),
          );
        await (_db.delete(
          _db.hermesOutboxItems,
        )..where((t) => t.messageBindingId.isInQuery(bindingIds))).go();
        // Receipts can outlive their message binding; remove those links too.
        // Unreferenced encrypted bytes remain owned by the existing vault GC.
        await (_db.delete(
          _db.hermesMessageMedia,
        )..where((t) => t.channelBindingId.equals(channel.id))).go();
        await (_db.delete(
          _db.hermesMessageBindings,
        )..where((t) => t.channelBindingId.equals(channel.id))).go();
        // Retain the route identity as a local tombstone against late snapshots.
        await (_db.update(
          _db.hermesChannelBindings,
        )..where((t) => t.id.equals(channel.id))).write(
          HermesChannelBindingsCompanion(
            remoteDeletedAt: Value(channel.remoteDeletedAt ?? _now()),
            requestedModelId: const Value(null),
            requestedProviderId: const Value(null),
            requestedModelMessageId: const Value(null),
          ),
        );
      }
      const guardedDelete =
          "kind='delete' AND json_extract(payload, '\$.$hermesDeleteFenceRequired') IS 1";
      final variables = [Variable(conversationId)];
      final guarded = await _db
          .customSelect(
            'SELECT client_action_id FROM hermes_conversation_mutations '
            'WHERE conversation_id=? AND $guardedDelete',
            variables: variables,
          )
          .get();
      for (final row in guarded) {
        deleteAdmissions.retireGuardedAction(
          row.read<String>('client_action_id'),
        );
      }
      // Guarded deletes are terminally retired. Already-dispatched deletes can
      // still reconcile remotely. Clear private rename payloads and ownership.
      await _db.customUpdate(
        'UPDATE hermes_conversation_mutations SET '
        "payload=CASE WHEN $guardedDelete THEN ? ELSE '{}' END,"
        "attempt_fence=attempt_fence+CASE WHEN kind='delete' AND NOT ($guardedDelete) "
        "THEN 0 ELSE 1 END,last_outcome=CASE WHEN (kind!='delete' OR ($guardedDelete)) "
        "AND last_outcome IN ('pending','unknown') THEN 'rejected' ELSE last_outcome END "
        'WHERE conversation_id=?',
        variables: [
          Variable(jsonEncode({hermesDeleteFenceRequired: true})),
          ...variables,
        ],
        updates: {_db.hermesConversationMutations},
      );
      await _db.deleteConversationChildrenCascade(conversationId);
      await (_db.update(
        _db.conversations,
      )..where((table) => table.id.equals(conversationId))).write(
        ConversationsCompanion(
          isDeleted: const Value(true),
          updatedAt: Value(_now()),
          pendingSync: const Value(false),
        ),
      );
    });
  }

  /// Resolves metadata work even while deletion intentionally blocks sends.
  Future<HermesConversationAddress?> conversationMutationAddress(int id) async {
    final bound = await requireChannelBinding(id);
    final root = bound.binding.rootChannelId;
    if (root == null) return null;
    return HermesConversationAddress(
      gatewayId: bound.gateway.gatewayId,
      rootChannelId: root,
      remoteConversationId: bound.binding.channelId,
    );
  }

  /// Restored work is visible but never replayed automatically.
  Future<List<HermesConversationMutationData>> pendingConversationMutations(
    String gatewayId,
  ) async {
    final mutations = _db.hermesConversationMutations;
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final rows =
        await (_db.select(mutations).join([
                innerJoin(
                  channels,
                  channels.conversationId.equalsExp(mutations.conversationId),
                ),
                innerJoin(
                  gateways,
                  gateways.id.equalsExp(channels.gatewayAccountId),
                ),
              ])
              ..where(
                gateways.gatewayId.equals(gatewayId) &
                    gateways.restoredAwaitingRecipient.equals(false) &
                    mutations.lastOutcome.isIn(['pending', 'unknown']) &
                    mutations.restoreQuarantined.equals(false),
              )
              ..orderBy([
                OrderingTerm.asc(mutations.createdAt),
                OrderingTerm.asc(mutations.clientActionId),
              ]))
            .get();
    return rows.map((r) => r.readTable(mutations)).toList(growable: false);
  }

  /// Advances the fence before HTTP, so an old answer cannot finish new work.
  Future<HermesConversationMutationData?> claimConversationMutation(
    String actionId, {
    bool dispatchesGuardedDelete = false,
    int? selectedFence,
  }) => _db.transaction(() async {
    final row = await (_db.select(
      _db.hermesConversationMutations,
    )..where((t) => t.clientActionId.equals(actionId))).getSingleOrNull();
    if (row == null ||
        (selectedFence != null && row.attemptFence != selectedFence) ||
        _unvalidatedDeleteSaves.containsKey((actionId, row.attemptFence)) ||
        row.restoreQuarantined ||
        !['pending', 'unknown'].contains(row.lastOutcome) ||
        !dispatchesGuardedDelete &&
            row.kind == 'delete' &&
            (jsonDecode(row.payload) as Map)[hermesDeleteFenceRequired] ==
                true) {
      return null;
    }
    _accountAuthority.requireFreshMessageAdmission();
    if (row.kind == 'rename' &&
        await conversationSendBlocked(row.conversationId)) {
      return null;
    }
    final bound = await requireChannelBinding(row.conversationId);
    if (bound.gateway.restoredAwaitingRecipient ||
        bound.gateway.recoveryState != HermesRecoveryState.normal) {
      return null;
    }
    // No mutation can be sent for an unconfirmed draft: the frozen API
    // requires a positive revision. Bind it only after its first descriptor.
    final expectedRevision = row.expectedRevision > 0
        ? row.expectedRevision
        : bound.binding.remoteRevision;
    if (expectedRevision < 1) return null;
    await (_db.update(
      _db.hermesConversationMutations,
    )..where((t) => t.clientActionId.equals(actionId))).write(
      HermesConversationMutationsCompanion(
        expectedRevision: Value(expectedRevision),
        attemptFence: Value(row.attemptFence + 1),
        lastOutcome: const Value('unknown'),
      ),
    );
    return row.copyWith(
      expectedRevision: expectedRevision,
      attemptFence: row.attemptFence + 1,
      lastOutcome: 'unknown',
    );
  });

  /// Saves the qualified metadata result and queues at most one stock command.
  Future<bool> finishConversationMutation(
    HermesConversationMutationData attempt, {
    required HermesConversationOutcome outcome,
    HermesConversationSnapshotEntry? descriptor,
    bool deleteDispatchRefused = false,
  }) => withHermesOutboxCommit(
    _db,
    () => _finishConversationMutationTransaction(
      attempt,
      outcome: outcome,
      descriptor: descriptor,
      deleteDispatchRefused: deleteDispatchRefused,
    ),
  );

  Future<bool> _finishConversationMutationTransaction(
    HermesConversationMutationData attempt, {
    required HermesConversationOutcome outcome,
    HermesConversationSnapshotEntry? descriptor,
    required bool deleteDispatchRefused,
  }) => _db.transaction(() async {
    final current =
        await (_db.select(_db.hermesConversationMutations)
              ..where((t) => t.clientActionId.equals(attempt.clientActionId)))
            .getSingleOrNull();
    if (current == null ||
        current.attemptFence != attempt.attemptFence ||
        current.stage != attempt.stage ||
        current.lastOutcome == 'accepted') {
      return false;
    }
    final bound = await requireChannelBinding(attempt.conversationId);
    if (bound.gateway.restoredAwaitingRecipient) return false;
    if (outcome == HermesConversationOutcome.accepted) {
      if (descriptor == null ||
          descriptor.address.gatewayId != bound.gateway.gatewayId ||
          descriptor.address.remoteConversationId != bound.binding.channelId ||
          descriptor.address.rootChannelId != bound.binding.rootChannelId ||
          descriptor.revision <= attempt.expectedRevision ||
          attempt.kind == 'delete' && !descriptor.deleted) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
      await applyConversationDescriptor(
        bound.gateway,
        descriptor,
        reconcileMutations: false,
      );
      await (_db.update(
        _db.hermesConversationMutations,
      )..where((t) => t.clientActionId.equals(attempt.clientActionId))).write(
        HermesConversationMutationsCompanion(
          stage: Value(
            attempt.kind == 'rename' ? 'commandPending' : 'submitted',
          ),
          lastOutcome: Value(attempt.kind == 'rename' ? 'pending' : 'accepted'),
        ),
      );
    } else {
      await (_db.update(
        _db.hermesConversationMutations,
      )..where((t) => t.clientActionId.equals(attempt.clientActionId))).write(
        HermesConversationMutationsCompanion(
          lastOutcome: Value(outcome.name),
          payload:
              attempt.kind == 'delete' &&
                  (jsonDecode(attempt.payload)
                          as Map)[hermesDeleteFenceRequired] ==
                      true &&
                  !deleteDispatchRefused
              ? Value(jsonEncode({'title': null}))
              : const Value.absent(),
          updatedAt: Value(_now()),
        ),
      );
    }
    return true;
  });

  Future<void> _reconcileConversationTitle(
    int conversationId,
    HermesConversationSnapshotEntry descriptor,
  ) async {
    final mutations = _db.hermesConversationMutations;
    final pending =
        await (_db.select(mutations)..where(
              (t) =>
                  t.conversationId.equals(conversationId) &
                  t.kind.equals('rename') &
                  t.stage.equals('metadataPending') &
                  t.lastOutcome.isIn(['pending', 'unknown']) &
                  t.restoreQuarantined.equals(false) &
                  t.attemptFence.isBiggerThanValue(0) &
                  t.expectedRevision.isSmallerThanValue(descriptor.revision),
            ))
            .get();
    for (final row in pending) {
      if ((jsonDecode(row.payload) as Map<String, dynamic>)['title'] !=
          descriptor.title) {
        continue;
      }
      // A newer authoritative title repairs the response, never reissues PATCH.
      // The existing gateway pump resumes the one durable stock title command.
      await (_db.update(
        mutations,
      )..where((t) => t.clientActionId.equals(row.clientActionId))).write(
        HermesConversationMutationsCompanion(
          stage: const Value('commandPending'),
          lastOutcome: const Value('pending'),
          updatedAt: Value(_now()),
        ),
      );
    }
  }

  /// Resumes a crash after metadata persistence without repeating the PATCH.
  Future<void> resumeConversationTitle(String actionId) async {
    final elapsed = Stopwatch()..start();
    historyDiagnostics?.call(
      LogEvents.chatConversationRenameStarted,
      fields: {'actionId': LogValue.token(actionId)},
    );
    try {
      await _durableQueue(
        () => _db.transaction(() => _queueConversationTitle(actionId)),
      );
      historyDiagnostics?.call(
        LogEvents.chatConversationRenameOk,
        fields: {
          'actionId': LogValue.token(actionId),
          'stage': LogValue.token('command_queue_settled'),
          'elapsedMs': LogValue.elapsed(elapsed.elapsed),
        },
      );
    } on Object catch (error) {
      historyDiagnostics?.call(
        error is TimeoutException
            ? LogEvents.chatConversationRenameTimedOut
            : LogEvents.chatConversationRenameFailed,
        fields: {
          'actionId': LogValue.token(actionId),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.hermesBackgroundSendPending
                : AppErrorCode.hermesSendAdmissionFailed,
          ),
          'elapsedMs': LogValue.elapsed(elapsed.elapsed),
        },
      );
      rethrow;
    }
  }

  Future<void> _queueConversationTitle(String actionId) async {
    final row = await (_db.select(
      _db.hermesConversationMutations,
    )..where((t) => t.clientActionId.equals(actionId))).getSingle();
    if (row.stage != 'commandPending' || row.restoreQuarantined) return;
    if (await conversationSendBlocked(row.conversationId)) return;
    final bound = await requireChannelBinding(row.conversationId);
    if (_accountAuthority.terminal ||
        _accountAuthority.authorizationRejected ||
        bound.gateway.restoredAwaitingRecipient ||
        bound.gateway.recoveryState != HermesRecoveryState.normal ||
        bound.gateway.availability == HermesGatewayAvailability.unavailable ||
        bound.binding.availability == HermesChannelAvailability.archived ||
        bound.binding.availability == HermesChannelAvailability.missing) {
      return;
    }
    final payload = jsonDecode(row.payload) as Map<String, dynamic>;
    final title = payload['title'] as String;
    await _queueLocalMessage(
      conversationId: row.conversationId,
      text: HermesNativeCommandBuilder.rename(title),
      stableClientMessageId: row.clientActionId,
    );
    await (_db.update(
      _db.hermesConversationMutations,
    )..where((t) => t.clientActionId.equals(actionId))).write(
      HermesConversationMutationsCompanion(
        stage: const Value('submitted'),
        lastOutcome: const Value('accepted'),
        updatedAt: Value(_now()),
      ),
    );
  }

  /// Reports saved admission truth; accepted rename means queued, not executed.
  Stream<HermesConversationResult<HermesConversationMutation>?>
  watchConversationMutation(int id) {
    final query = _db.select(_db.hermesConversationMutations)
      ..where((t) => t.conversationId.equals(id))
      ..orderBy([
        (t) => OrderingTerm.desc(const CustomExpression<int>('rowid')),
      ])
      ..limit(1);
    return query.watchSingleOrNull().map(_conversationMutationResult);
  }

  Stream<HermesConversationResult<HermesConversationMutation>?>
  watchConversationMutationAction(String clientActionId) =>
      (_db.select(_db.hermesConversationMutations)
            ..where((t) => t.clientActionId.equals(clientActionId)))
          .watchSingleOrNull()
          .map(_conversationMutationResult);

  /// Reads the exact action after transport work; another action cannot settle it.
  Future<HermesConversationResult<HermesConversationMutation>?>
  loadConversationMutation(String clientActionId) async {
    final row = await (_db.select(
      _db.hermesConversationMutations,
    )..where((t) => t.clientActionId.equals(clientActionId))).getSingleOrNull();
    return _conversationMutationResult(row);
  }

  HermesConversationResult<HermesConversationMutation>?
  _conversationMutationResult(HermesConversationMutationData? row) {
    if (row == null) return null;
    return switch (row.lastOutcome) {
      'accepted' => HermesConversationResult.accepted(_mutationIdentity(row)),
      'rejected' =>
        row.kind == 'delete' &&
                (jsonDecode(row.payload) as Map)[hermesDeleteFenceRequired] ==
                    true
            ? hermesDeleteAdmissionRefusal
            : const HermesConversationResult.rejected(
                'conversation_mutation_rejected',
              ),
      'unknown' => const HermesConversationResult.unknown(),
      _ => HermesConversationResult.pending(_mutationIdentity(row)),
    };
  }

  Future<HermesQueuedText> queueModelOverride(
    int conversationId, {
    required String modelId,
    String? providerId,
  }) {
    final text = HermesNativeCommandBuilder.modelOverride(
      modelId,
      provider: providerId,
    );
    return _db.transaction(() async {
      final queued = await _queueLocalMessage(
        conversationId: conversationId,
        text: text,
      );
      await (_db.update(
        _db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(conversationId))).write(
        HermesChannelBindingsCompanion(
          requestedModelId: Value(modelId),
          requestedProviderId: Value(providerId),
          requestedModelMessageId: Value(queued.clientMessageId),
        ),
      );
      return queued;
    });
  }

  Stream<HermesRequestedModel?> watchRequestedModel(int conversationId) =>
      (_db.select(_db.hermesChannelBindings)
            ..where((t) => t.conversationId.equals(conversationId)))
          .watchSingleOrNull()
          .map(
            (row) => row?.requestedModelMessageId == null
                ? null
                : HermesRequestedModel(
                    modelId: row!.requestedModelId!,
                    providerId: row.requestedProviderId,
                    clientMessageId: row.requestedModelMessageId!,
                  ),
          );
}

final class _DeleteWriteInvalidated implements Exception {
  const _DeleteWriteInvalidated(this.refusal);
  final HermesConversationResult<HermesConversationMutation> refusal;
}
