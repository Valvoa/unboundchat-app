// SPDX-License-Identifier: MIT
import 'store/hermes_outbox_receipt_store.dart';
import '../chat/domain/conversation_read_boundary.dart';
import '../../core/database/conversation_preferences_store.dart';
import 'dart:async';

import '../../services/e2e/agent_profile.dart';
import '../../services/icon_classifier/conversation_icon_classifier.dart';
import '../../services/icon_classifier/hermes_title_icons.dart';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../core/database/database.dart';
import '../../core/async/bounded.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_fields.dart';
import '../../core/database/tables.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import 'hermes_media.dart';
import 'hermes_messenger.dart';
import 'hermes_conversation_address.dart';
import 'hermes_conversation_repository.dart';
import 'hermes_transfer_queue.dart';
import 'hermes_management_repository.dart';
import 'hermes_interactive_messenger.dart';
import 'hermes_recovery.dart';
import 'hermes_missed_messages.dart';
import 'hermes_rich_message.dart';
import 'hermes_transcript_export.dart';
import 'store/hermes_conversation_store.dart';
import 'store/src/hermes_conversation_store_hooks.dart';
export 'store/hermes_conversation_store.dart'
    show
        HermesConversationGatewayAdmission,
        HermesConversationDescriptorCheck,
        HermesConversationDescriptorQuarantine,
        HermesRequestedModel;

import 'store/hermes_e2e_store.dart';
import 'store/src/hermes_e2e_store_hooks.dart';
import 'store/hermes_inbound_store.dart';
import 'store/src/hermes_inbound_store_hooks.dart';
export 'store/src/hermes_inbound_store_hooks.dart'
    show HermesRemoteEventQuarantine;
import 'store/hermes_interactive_store.dart';
import 'store/src/hermes_interactive_store_hooks.dart';
import 'store/hermes_management_store.dart';
import 'store/hermes_media_store.dart';
import 'store/src/hermes_media_store_hooks.dart';
import 'store/hermes_store_context.dart';
import 'store/hermes_outbox_store.dart';
import 'store/hermes_topology_store.dart';
import 'store/src/hermes_topology_store_hooks.dart';
import 'store/hermes_transcript_export_store.dart';

part 'drift_hermes_crash_decisions.dart';
part 'drift_hermes_conversations.dart';
part 'drift_hermes_engine_snapshot.dart';
part 'drift_hermes_icon_backfill.dart';
part 'drift_hermes_e2e.dart';
part 'drift_hermes_history_import.dart';
part 'drift_hermes_conversation_mutations.dart';
part 'drift_hermes_outbox.dart';
part 'drift_hermes_outbox_clock.dart';
part 'drift_hermes_notifications.dart';
part 'drift_hermes_prompts.dart';

final class DriftHermesMessengerRepository
    with _DriftHermesConversationMutations, _DriftHermesOutboxHolds
    implements
        HermesMessengerRepository,
        ExactConversationReadRepository,
        HermesConversationRepository,
        HermesConversationBindingLookup,
        HermesRelayLifecycleRepository,
        HermesRecoveryRepository,
        HermesMissedMessagesRepository,
        HermesManagementCacheRepository,
        HermesRichMessengerRepository,
        HermesInteractiveMessengerRepository,
        HermesMediaStorageRepository,
        HermesMediaTransferRepository,
        HermesMediaReceiptHistoryRepository,
        HermesCatchUpSink,
        HermesOutboxClaimRelease,
        HermesOutboxConnectionRecovery,
        HermesTranscriptExportReader {
  DriftHermesMessengerRepository(
    AppDatabase db, {
    HermesAccountAuthority? accountAuthority,
    String Function()? clientMessageIdGenerator,
    String Function()? promptAnswerIdGenerator,
    DateTime Function()? now,
    Timer Function(Duration, void Function())? timerFactory,
    this.onLocalSendAccepted,
    this.reserveOutboxWake,
    this.historyDiagnostics,
    ConversationIconClassifier? iconClassifier,
    bool Function()? iconOwnerIsCurrent,
  }) : _context = HermesStoreContext(
         db,
         accountAuthority: accountAuthority,
         clientMessageIdGenerator: clientMessageIdGenerator,
         promptAnswerIdGenerator: promptAnswerIdGenerator,
         now: now,
         timerFactory: timerFactory,
         reserveOutboxWake: reserveOutboxWake,
         iconClassifier: iconClassifier,
         iconOwnerIsCurrent: iconOwnerIsCurrent,
       );

  /// Content-free hook after the durable acceptance fence settles.
  final void Function()? onLocalSendAccepted;

  /// Reserves OS execution before acceptance; release spans the transaction only.
  final Future<void Function()> Function()? reserveOutboxWake;

  /// Required diagnostic sink for history import, verified snapshots and restored routes.
  void Function(LogEvent, {required Map<String, LogValue> fields})?
  historyDiagnostics;
  // Keep our HTTP acceptance claims until settlement; echoes may delete rows first.
  final Map<int, HermesOutboxAttemptFence> _analyticsSendClaims = {};
  final HermesStoreContext _context;
  AppDatabase get _db => _context.db;
  HermesAccountAuthority get _accountAuthority => _context.accountAuthority;
  String Function() get _clientMessageIdGenerator =>
      _context.clientMessageIdGenerator;
  DateTime Function() get _now => _context.now;
  HermesTitleIcons get _titleIcons => _context.titleIcons;
  @override
  late final _outboxStore = _createOutboxStore();
  late final HermesInboundStore _inboundStore = HermesInboundStore(
    _context,
    HermesInboundStoreHooks(
      historyDiagnostics: () => historyDiagnostics,
      validateId: _validateId,
      validateText: _validateText,
      validateCanonicalUuid: _validateCanonicalUuid,
      validateRecoveryCursor: _validateRecoveryCursor,
      applyConversationDescriptor: _applyConversationDescriptor,
      applyHermesEventProjections: (id, event) =>
          _applyHermesEventProjections(id, event),
      findConversationId: findConversationId,
      mediaStore: () => _mediaStore,
      catchingUpGateways: () => _catchingUpGateways,
      catchUpChanges: () => _catchUpChanges,
    ),
  );
  late final _mediaStore = HermesMediaStore(
    _context,
    HermesMediaStoreHooks(
      requireRecoveryFence: _inboundStore.requireRecoveryFence,
      requireRecoveryReady: _inboundStore.requireRecoveryReady,
      validateId: _validateId,
      validateRecoveryCursor: _validateRecoveryCursor,
      confirmExactAcknowledgement: _inboundStore.confirmExactAcknowledgement,
      applyConversationDescriptor: _applyConversationDescriptor,
      outboxForLocalMessage: _outboxForLocalMessage,
      requireQueueableOutboxAction: _requireQueueableOutboxAction,
      queueLocalMessage: _queueLocalMessage,
      validateText: _validateText,
      validateCanonicalUuid: _validateCanonicalUuid,
      finishOutboxAttempt: _finishOutboxAttempt,
      releaseUnsentOutboxAttempt: _releaseUnsentOutboxAttempt,
      e2eGatewayIds: () => _context.e2eGateways.ids,
      markOutboxItemAccepted: markOutboxItemAccepted,
    ),
  );
  late final _interactiveStore = HermesInteractiveStore(
    _context,
    HermesInteractiveStoreHooks(
      validateId: _validateId,
      validateCanonicalUuid: _validateCanonicalUuid,
      validateText: _validateText,
      requireConversationSendAllowed: _requireConversationSendAllowed,
      touchConversationForLocalQueue: _touchConversationForLocalQueue,
      validateRemoteEvent: _inboundStore.validateRemoteEvent,
      applyRemoteEvent: _inboundStore.applyRemoteEvent,
    ),
  );
  late final _topologyStore = HermesTopologyStore(
    _context,
    HermesTopologyStoreHooks(
      validateId: _validateId,
      validateDisplayName: _validateDisplayName,
      engineSnapshotSettings: _engineSnapshotSettings,
    ),
  );
  @override
  late final _e2eStore = _createE2eStore();
  @override
  late final _conversationStore = _createConversationStore();
  late final _managementStore = HermesManagementStore(_context);
  late final _transcriptExportStore = HermesTranscriptExportStore(_context);

  @visibleForTesting
  Future<void> settleIconAssignments() => _titleIcons.settle();

  /// Returns the route of the saved prompt without trusting a UI route hint.
  Future<int> promptConversationId(int localMessageId) =>
      _interactiveStore.promptConversationId(localMessageId);

  /// Adopts only the app scope sent inside a verified connector envelope.
  Future<void> adoptE2eScope(
    String gatewayId,
    String deviceId,
    String generation,
  ) => _e2eStore.adoptE2eScope(gatewayId, deviceId, generation);

  /// Admission comes only from a qualified, current recipient snapshot.
  @override
  bool hasUsableConversationRoot(String gatewayId) =>
      _conversationStore.hasUsableConversationRoot(gatewayId);

  /// Only qualified recipient evidence grants admission. Partial pages extend
  /// the same scope; they cannot erase roots or retain an earlier scope.
  @override
  void setConversationAdmission(
    String gatewayId,
    HermesConversationGatewayAdmission? admission, {
    bool complete = true,
  }) => _conversationStore.setConversationAdmission(
    gatewayId,
    admission,
    complete: complete,
  );

  @override
  Future<HermesConversationResult<HermesConversationDraft>>
  createConversationDraft(String gatewayId) => _createDraft(gatewayId);

  /// Creates the binding and first outbox item as one rollback unit.
  @override
  Future<HermesConversationResult<HermesConversationDraft>>
  createConversationWithText(String gatewayId, String text) =>
      createConversationWithFirstMessage(gatewayId, (id) async {
        await queueText(conversationId: id, text: text);
      });

  /// First media uses the same transaction, with foreground queue admission.
  @override
  Future<HermesConversationResult<HermesConversationDraft>>
  createConversationWithFirstMessage(
    String gatewayId,
    Future<void> Function(int conversationId) queueFirstMessage,
  ) => _durableQueue(
    () =>
        _conversationStore.createWithFirstMessage(gatewayId, queueFirstMessage),
  );

  @override
  Future<HermesConversationResult<HermesConversationAddress>>
  loadConversationAddress(int localConversationId) =>
      _conversationStore.loadAddress(localConversationId);

  @override
  Future<HermesConversationResult<void>> applyConversationSnapshot(
    HermesConversationSnapshot snapshot, {
    bool complete = true,
  }) => _applyConversationSnapshot(snapshot, complete: complete);

  @override
  Future<HermesConversationResult<HermesConversationMutation>>
  renameConversation(int localConversationId, {required String title}) =>
      _persistConversationMutation(
        localConversationId,
        kind: 'rename',
        title: title,
      );

  @override
  Stream<HermesConversationResult<HermesConversationMutation>?>
  watchConversationMutationAction(String clientActionId) =>
      _conversationStore.watchConversationMutationAction(clientActionId);

  @override
  Future<HermesConversationResult<HermesConversationMutation>>
  deleteConversation(int localConversationId) =>
      _persistConversationMutation(localConversationId, kind: 'delete');

  /// Gateways whose relay session is fetching backlog right now. RAM only:
  /// see [HermesCatchUpSink].
  final Set<String> _catchingUpGateways = <String>{};

  /// Broadcasts the gateway id whose catch-up truth just changed, so open
  /// delivery streams can re-project their last rows without a database read.
  final StreamController<String> _catchUpChanges =
      StreamController<String>.broadcast(sync: true);

  @override
  Stream<List<HermesMissedMessagesNotice>> watchMissedMessages(
    int conversationId,
  ) => _inboundStore.watchMissedMessages(conversationId);

  @override
  Future<void> markMissedMessagesShown(
    int conversationId,
    String noticeId, {
    int? expectedMessageCount,
  }) => _inboundStore.markMissedMessagesShown(
    conversationId,
    noticeId,
    expectedMessageCount: expectedMessageCount,
  );

  @override
  void setGatewayCatchingUp(String gatewayId, {required bool catchingUp}) =>
      _inboundStore.setGatewayCatchingUp(gatewayId, catchingUp: catchingUp);

  @visibleForTesting
  Set<String> get debugCatchingUpGateways =>
      Set<String>.unmodifiable(_catchingUpGateways);

  static final RegExp _canonicalUuidPattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  @override
  Future<bool> requestMediaDecline({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
  }) => _mediaStore.requestMediaDecline(
    gatewayId: gatewayId,
    receiptId: receiptId,
    transferFence: transferFence,
  );

  @override
  Future<List<HermesMediaAcknowledgement>> loadMediaAcknowledgements(
    HermesRecoveryFence recovery,
    int target,
  ) => _mediaStore.loadMediaAcknowledgements(recovery, target);
  @override
  Future<HermesGatewayRecoverySnapshot> confirmMediaAcknowledgement(
    HermesRecoveryFence recovery,
    int target,
    List<HermesMediaAcknowledgement> acknowledged,
  ) => _mediaStore.confirmMediaAcknowledgement(recovery, target, acknowledged);

  @override
  Future<bool> finishMediaReceipt(
    HermesMediaReceipt receipt, {
    HermesStoredMedia? verified,
    HermesMediaReasonCode? failure,
  }) => _mediaStore.finishMediaReceipt(
    receipt,
    verified: verified,
    failure: failure,
  );

  @override
  Future<bool> requestRecipientMediaHistory({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
    required HermesMediaRemoteIdentity identity,
    required HermesMediaAssetVersion assetVersion,
    required void Function() requireCurrent,
  }) => _mediaStore.requestRecipientMediaHistory(
    gatewayId: gatewayId,
    receiptId: receiptId,
    transferFence: transferFence,
    identity: identity,
    assetVersion: assetVersion,
    requireCurrent: requireCurrent,
  );

  @override
  Future<HermesMediaReceipt?> prepareMediaReceipt({
    required HermesRecoveryFence recovery,
    required HermesMediaRemoteIdentity identity,
    required HermesRemoteEvent event,
  }) => _mediaStore.prepareMediaReceipt(
    recovery: recovery,
    identity: identity,
    event: event,
  );

  @override
  Stream<Set<String>> watchMediaCancellationGatewayIds() =>
      _mediaStore.watchMediaCancellationGatewayIds();
  @override
  Future<List<HermesMediaCancellation>> claimMediaCancellations(
    String gatewayId,
    HermesMediaRemoteIdentity identity,
  ) => _mediaStore.claimMediaCancellations(gatewayId, identity);
  @override
  Future<bool> finishMediaCancellation(
    HermesMediaCancellation work, {
    required bool cancelled,
  }) => _mediaStore.finishMediaCancellation(work, cancelled: cancelled);

  @override
  Future<HermesQueuedText> queueMedia({
    required int conversationId,
    required HermesMediaAssetVersion asset,
    String caption = '',
  }) => _durableQueue(
    () => _mediaStore.queueMedia(
      conversationId: conversationId,
      asset: asset,
      caption: caption,
    ),
  );

  @override
  Future<HermesMediaTransfer?> loadOutboundMedia(int localMessageId) =>
      _mediaStore.loadOutboundMedia(localMessageId);

  @override
  Future<HermesMediaTransfer?> prepareOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaRemoteIdentity identity,
  }) => _mediaStore.prepareOutboundMedia(outbox: outbox, identity: identity);

  @override
  Future<bool> beginMediaRemoteAction(
    HermesOutboxAttemptFence outbox,
    HermesMediaTransfer transfer, {
    void Function(HermesMediaRemoteStartReceipt)? onFirstWrite,
  }) => _mediaStore.beginMediaRemoteAction(
    outbox,
    transfer,
    onFirstWrite: onFirstWrite,
  );

  @override
  Future<bool> settleAbandonedOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required DateTime retryAt,
    HermesMediaRemoteStartReceipt? refusedFirstUpload,
  }) => _mediaStore.settleAbandonedOutboundMedia(
    outbox: outbox,
    transfer: transfer,
    retryAt: retryAt,
    refusedFirstUpload: refusedFirstUpload,
  );

  @override
  Future<bool> finishOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required HermesMediaTransferState state,
    String? relayMediaId,
    HermesMediaReasonCode? reason,
    HermesOutboxAcceptance? acceptance,
  }) => _settleSendWithAnalytics(
    outbox,
    acceptance: state == HermesMediaTransferState.ready && relayMediaId != null
        ? acceptance
        : null,
    releaseClaim: false,
    settle: () => _mediaStore.finishOutboundMedia(
      outbox: outbox,
      transfer: transfer,
      state: state,
      relayMediaId: relayMediaId,
      reason: reason,
      acceptance: acceptance,
    ),
  );

  @override
  Future<HermesStoredMedia?> readMediaAsset(HermesMediaAssetVersion version) =>
      _mediaStore.readMediaAsset(version);

  @override
  Stream<HermesStoredMedia?> watchMediaAsset(HermesMediaAssetVersion version) =>
      _mediaStore.watchMediaAsset(version);

  @override
  Future<void> markMediaFirstPlayed(HermesMediaAssetVersion version) =>
      _mediaStore.markMediaFirstPlayed(version);

  @override
  HermesMediaVaultPort createMediaVault({
    bool allowGuestE2e = false,
    required LocalDataIdentity identity,
    required LocalDataWorkAdmissionBarrier admission,
    required LocalDataExportOperationBarrier exports,
    required bool Function() isCurrent,
  }) => _mediaStore.createMediaVault(
    allowGuestE2e: allowGuestE2e,
    identity: identity,
    admission: admission,
    exports: exports,
    isCurrent: isCurrent,
  );

  @override
  Stream<HermesCachedManagementTopology> watchManagementTopology() =>
      _managementStore.watchManagementTopology();

  @override
  Stream<List<Message>> watchConversationMessages(int conversationId) {
    final query = _db.select(_db.messages)
      ..where(
        (message) =>
            message.conversationId.equals(conversationId) &
            message.isDeleted.equals(false),
      )
      ..orderBy([
        (message) => OrderingTerm.asc(message.createdAt),
        (message) => OrderingTerm.asc(message.id),
      ]);
    return query.watch().asyncMap((messages) async {
      await _requireHermesConversation(conversationId);
      return messages;
    });
  }

  @override
  Stream<List<HermesPendingMediaFile>> watchPendingMedia(int conversationId) =>
      _mediaStore.watchPendingMedia(conversationId);

  @override
  Stream<HermesStoredMedia?> watchMessageMedia(int localMessageId) =>
      _mediaStore.watchMessageMedia(localMessageId);

  @override
  HermesTranscriptWindow openTranscriptWindow(int conversationId, int size) =>
      _interactiveStore.openTranscriptWindow(conversationId, size);

  @override
  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  }) => _interactiveStore.watchRichConversationMessages(
    conversationId,
    limit: limit,
  );

  @override
  Future<HermesTranscript> readTranscript(int conversationId) =>
      _transcriptExportStore.readTranscript(conversationId);

  @override
  Future<HermesConversationBinding> loadConversationBinding(
    int conversationId,
  ) => _interactiveStore.loadConversationBinding(conversationId);

  @override
  Future<HermesQueuedText> queueReply({
    required int conversationId,
    required int targetLocalMessageId,
    required String text,
  }) => _durableQueue(
    () => _interactiveStore.queueReply(
      conversationId: conversationId,
      targetLocalMessageId: targetLocalMessageId,
      text: text,
    ),
  );

  @override
  Future<HermesPromptAnswerTarget> loadPromptAnswerTarget(
    int promptLocalMessageId,
  ) => _interactiveStore.loadPromptAnswerTarget(promptLocalMessageId);

  @override
  Future<HermesPromptAnswerAttempt> preparePromptAnswer({
    required HermesPromptAnswerTarget target,
    required String optionId,
    required String deviceId,
    required String deviceGeneration,
  }) => _interactiveStore.preparePromptAnswer(
    target: target,
    optionId: optionId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
  );

  @override
  Future<List<HermesPromptAnswerAttempt>> claimResumablePromptAnswers({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
  }) => _interactiveStore.claimResumablePromptAnswers(
    gatewayId: gatewayId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
  );

  @override
  Future<bool> finishPromptAnswerAttempt(
    HermesPromptAnswerAttempt attempt,
    HermesPromptAnswerOutcome outcome,
  ) => _interactiveStore.finishPromptAnswerAttempt(attempt, outcome);

  @override
  Future<void> recoverInterruptedPromptAnswers() =>
      _interactiveStore.recoverInterruptedPromptAnswers();

  @override
  Future<void> markReadExact(
    int conversationId,
    ConversationReadBoundary boundary,
    DateTime legacyReadThrough,
  ) => _inboundStore.markReadExact(conversationId, boundary, legacyReadThrough);

  @override
  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  }) => _inboundStore.markConversationRead(
    conversationId,
    readThrough: readThrough,
  );

  @override
  Future<void> renameConversationLocally(int conversationId, String title) =>
      _renameConversationLocally(conversationId, title);

  @override
  Future<void> setBookmarkedLocally(
    int conversationId, {
    required bool bookmarked,
  }) => _db.transaction(() async {
    await _requireHermesConversation(conversationId);
    await ConversationPreferencesStore(
      _db,
    ).setBookmarked(conversationId, bookmarked);
  });

  // Filing is device-local. `updatedAt` is left
  // alone on purpose: it tracks message activity and orders the chat list, so
  // filing a chat must not reorder it.
  @override
  Future<void> setFolderLocally(int conversationId, {required int? folderId}) {
    return _db.transaction(() async {
      await _requireHermesConversation(conversationId);
      if (folderId != null) {
        // `conversations.folderId` carries a real FK, so an unknown or
        // soft-deleted folder must fail closed here rather than surface as a
        // raw SQLite constraint error.
        final folder =
            await (_db.select(_db.folders)..where(
                  (table) =>
                      table.id.equals(folderId) & table.isDeleted.equals(false),
                ))
                .getSingleOrNull();
        if (folder == null) {
          throw const HermesMessengerException(
            HermesMessengerFailure.invalidId,
          );
        }
      }
      await (_db.update(
        _db.conversations,
      )..where((table) => table.id.equals(conversationId))).write(
        ConversationsCompanion(
          folderId: Value(folderId),
          pendingSync: const Value(false),
        ),
      );
    });
  }

  @override
  Future<void> applyConfirmedChannelRename({
    required int conversationId,
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) {
    _validateId(gatewayId);
    _validateId(channelId);
    _validateDisplayName(displayName);
    return _db.transaction(() async {
      await _requireHermesConversation(conversationId);
      final bound = await _requireChannelBinding(conversationId);
      // The confirmation names one exact channel. A binding that moved while
      // the relay was answering is a different channel, not a rename target.
      if (bound.gateway.gatewayId != gatewayId ||
          bound.binding.channelId != channelId) {
        throw const HermesMessengerException(
          HermesMessengerFailure.channelNotFound,
        );
      }
      await (_db.update(
        _db.conversations,
      )..where((table) => table.id.equals(conversationId))).write(
        ConversationsCompanion(
          title: Value(displayName),
          pendingSync: const Value(false),
        ),
      );
      await ConversationPreferencesStore(_db).apply(conversationId);
      _titleIcons.schedule(conversationId, displayName);
      await (_db.update(
        _db.hermesChannelBindings,
      )..where((table) => table.id.equals(bound.binding.id))).write(
        HermesChannelBindingsCompanion(
          displayName: Value(displayName),
          updatedAt: Value(_now()),
        ),
      );
    });
  }

  Future<({HermesChannelBinding binding, HermesGatewayAccount gateway})>
  _requireChannelBinding(int conversationId) =>
      _conversationStore.requireChannelBinding(conversationId);

  /// Only a missing route permits deletion without remote confirmation.
  /// Supply [legacyRecipientId] only after excluding this gateway's protected pin.
  Future<String?> conversationDeleteRemoteBlockCode(
    int id, {
    String? legacyRecipientId,
  }) => _conversationDeleteRemoteBlockCode(
    id,
    legacyRecipientId: legacyRecipientId,
  );

  /// Collection is unnecessary for text-only deletion and never opens a vault.
  Future<bool> hasUnreferencedMedia() => _hasUnreferencedMedia();

  @override
  Future<void> deleteConversationLocally(int conversationId) =>
      _deleteConversationLocally(conversationId);

  @override
  Stream<Set<String>> watchPendingGatewayIds() {
    final outbox = _db.hermesOutboxItems;
    final bindings = _db.hermesMessageBindings;
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final query = _db.select(outbox).join([
      innerJoin(bindings, bindings.id.equalsExp(outbox.messageBindingId)),
      innerJoin(channels, channels.id.equalsExp(bindings.channelBindingId)),
      innerJoin(gateways, gateways.id.equalsExp(channels.gatewayAccountId)),
    ]);
    return query.watch().map(
      (rows) => Set.unmodifiable(
        rows.map((row) => row.readTable(gateways).gatewayId),
      ),
    );
  }

  @override
  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) => _watchConversationDelivery(conversationId);

  @override
  Stream<Set<String>> watchAutomaticOutboxGatewayIds() =>
      _watchAutomaticOutboxGatewayIds();

  @override
  Future<int?> findConversationId({
    required String gatewayId,
    required String channelId,
  }) async {
    _validateId(gatewayId);
    _validateId(channelId);
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final conversations = _db.conversations;
    final row =
        await (_db.select(channels).join([
              innerJoin(
                gateways,
                gateways.id.equalsExp(channels.gatewayAccountId),
              ),
              innerJoin(
                conversations,
                conversations.id.equalsExp(channels.conversationId),
              ),
            ])..where(
              gateways.gatewayId.equals(gatewayId) &
                  channels.channelId.equals(channelId) &
                  conversations.kind.equalsValue(ConversationKind.hermesRelay) &
                  conversations.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    return row?.readTable(channels).conversationId;
  }

  @override
  Future<HermesNotificationMessage?> findNotificationMessage({
    required String gatewayId,
    required String channelId,
    required String eventId,
    ({int bindingId, int sequence})? desktopDelivery,
  }) => _inboundStore.findNotificationMessage(
    gatewayId: gatewayId,
    channelId: channelId,
    eventId: eventId,
    desktopDelivery: desktopDelivery,
  );

  @override
  Future<HermesConversationBinding> bindChannel({
    required String gatewayId,
    required String localDeviceId,
    required String channelId,
    required String displayName,
  }) {
    _validateId(gatewayId);
    _validateId(localDeviceId);
    _validateId(channelId);
    _validateDisplayName(displayName);

    return _db.transaction(() async {
      final now = _now();
      var gateway = await (_db.select(
        _db.hermesGatewayAccounts,
      )..where((table) => table.gatewayId.equals(gatewayId))).getSingleOrNull();
      if (gateway == null) {
        final gatewayRowId = await _db
            .into(_db.hermesGatewayAccounts)
            .insert(
              HermesGatewayAccountsCompanion.insert(
                gatewayId: gatewayId,
                localDeviceId: localDeviceId,
                createdAt: Value(now),
                updatedAt: Value(now),
              ),
            );
        gateway = await (_db.select(
          _db.hermesGatewayAccounts,
        )..where((table) => table.id.equals(gatewayRowId))).getSingle();
      } else if (gateway.localDeviceId != localDeviceId) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayDeviceMismatch,
        );
      }

      final existing =
          await (_db.select(_db.hermesChannelBindings)
                ..where((table) => table.gatewayAccountId.equals(gateway!.id))
                ..where((table) => table.channelId.equals(channelId)))
              .getSingleOrNull();
      if (existing != null) {
        final conversation = await _requireHermesConversation(
          existing.conversationId,
          allowDeleted: true,
        );
        // The relay name is the single source of truth: a local-only title is
        // replaced here rather than sticking and silencing remote renames.
        if (!conversation.isDeleted &&
            (conversation.title != displayName || conversation.pendingSync)) {
          await (_db.update(
            _db.conversations,
          )..where((table) => table.id.equals(existing.conversationId))).write(
            ConversationsCompanion(
              title: Value(displayName),
              pendingSync: const Value(false),
            ),
          );
          _titleIcons.schedule(existing.conversationId, displayName);
        }
        await (_db.update(
          _db.hermesChannelBindings,
        )..where((table) => table.id.equals(existing.id))).write(
          HermesChannelBindingsCompanion(
            displayName: Value(displayName),
            updatedAt: Value(now),
          ),
        );
        return HermesConversationBinding(
          conversationId: existing.conversationId,
          gatewayId: gatewayId,
          channelId: channelId,
        );
      }

      final conversationId = await _db
          .into(_db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: displayName,
              agentSettings: _engineSnapshotSettings(gatewayId),
              kind: const Value(ConversationKind.hermesRelay),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      await _db
          .into(_db.hermesChannelBindings)
          .insert(
            HermesChannelBindingsCompanion.insert(
              gatewayAccountId: gateway.id,
              conversationId: conversationId,
              channelId: channelId,
              legacyChannelId: Value(channelId),
              displayName: displayName,
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      await ConversationPreferencesStore(_db).apply(conversationId);
      _titleIcons.schedule(conversationId, displayName);
      return HermesConversationBinding(
        conversationId: conversationId,
        gatewayId: gatewayId,
        channelId: channelId,
      );
    });
  }

  @override
  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  }) {
    _validateText(text);
    return _durableQueue(
      () => _queueLocalMessage(conversationId: conversationId, text: text),
    );
  }

  Future<HermesQueuedText> _queueLocalMessage({
    required int conversationId,
    required String text,
    String? stableClientMessageId,
  }) {
    final transferOwner = HermesQueueTransferOwner.capture();
    _accountAuthority.requireFreshMessageAdmission();
    final clientMessageId =
        stableClientMessageId ?? _clientMessageIdGenerator();
    _validateId(clientMessageId);

    return _db.transaction(() async {
      await _requireHermesConversation(conversationId);
      await _requireConversationSendAllowed(conversationId);
      final channel =
          await (_db.select(_db.hermesChannelBindings)
                ..where((table) => table.conversationId.equals(conversationId)))
              .getSingleOrNull();
      if (channel == null) {
        throw const HermesMessengerException(
          HermesMessengerFailure.channelNotFound,
        );
      }
      final gateway =
          await (_db.select(_db.hermesGatewayAccounts)
                ..where((table) => table.id.equals(channel.gatewayAccountId)))
              .getSingle();
      if (gateway.recoveryState != HermesRecoveryState.normal ||
          gateway.restoredAwaitingRecipient) {
        throw const HermesMessengerException(
          HermesMessengerFailure.recoveryBlocked,
        );
      }
      if (gateway.availability == HermesGatewayAvailability.unavailable ||
          channel.availability == HermesChannelAvailability.archived ||
          channel.availability == HermesChannelAvailability.missing) {
        throw const HermesMessengerException(
          HermesMessengerFailure.channelUnavailable,
        );
      }
      _accountAuthority.requireFreshMessageAdmission();
      transferOwner?.requireRoute(
        gateway.gatewayId,
        channel.channelId,
        gateway.localDeviceId,
        gateway.deviceGeneration,
      );

      final now = _now();
      final localMessageId = await _db
          .into(_db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversationId,
              content: text,
              role: MessageRole.user,
              status: MessageStatus.sending,
              createdAt: Value(now),
              syncId: const Value(null),
              pendingSync: const Value(false),
            ),
          );
      final messageBindingId = await _db
          .into(_db.hermesMessageBindings)
          .insert(
            HermesMessageBindingsCompanion.insert(
              channelBindingId: channel.id,
              localMessageId: localMessageId,
              author: HermesMessageAuthor.user,
              direction: HermesMessageDirection.outbound,
              clientMessageId: Value(clientMessageId),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      await _db
          .into(_db.hermesOutboxItems)
          .insert(
            HermesOutboxItemsCompanion.insert(
              messageBindingId: messageBindingId,
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      await _touchConversationForLocalQueue(conversationId, now);
      transferOwner?.requireRoute(
        gateway.gatewayId,
        channel.channelId,
        gateway.localDeviceId,
        gateway.deviceGeneration,
      );
      return HermesQueuedText(
        localMessageId: localMessageId,
        clientMessageId: clientMessageId,
      );
    });
  }

  @override
  Future<HermesGatewayDeliverySnapshot?> loadGatewayDeliverySnapshot(
    String gatewayId,
  ) {
    _validateId(gatewayId);
    return _db.transaction(() async {
      final gateway = await (_db.select(
        _db.hermesGatewayAccounts,
      )..where((table) => table.gatewayId.equals(gatewayId))).getSingleOrNull();
      if (gateway == null) return null;

      final outbox = _db.hermesOutboxItems;
      final bindings = _db.hermesMessageBindings;
      final channels = _db.hermesChannelBindings;
      final gateways = _db.hermesGatewayAccounts;
      final messages = _db.messages;
      final pendingRows =
          await (_db.select(outbox).join([
                  innerJoin(
                    bindings,
                    bindings.id.equalsExp(outbox.messageBindingId),
                  ),
                  innerJoin(
                    channels,
                    channels.id.equalsExp(bindings.channelBindingId),
                  ),
                  innerJoin(
                    gateways,
                    gateways.id.equalsExp(channels.gatewayAccountId),
                  ),
                  innerJoin(
                    messages,
                    messages.id.equalsExp(bindings.localMessageId),
                  ),
                ])
                ..where(gateways.id.equals(gateway.id))
                ..orderBy([OrderingTerm.asc(outbox.id)]))
              .get();
      final pending = pendingRows
          .map((row) {
            final item = row.readTable(outbox);
            final binding = row.readTable(bindings);
            final channel = row.readTable(channels);
            final message = row.readTable(messages);
            final clientMessageId = binding.clientMessageId;
            if (clientMessageId == null ||
                binding.author != HermesMessageAuthor.user ||
                binding.direction != HermesMessageDirection.outbound ||
                message.conversationId != channel.conversationId ||
                message.role != MessageRole.user) {
              throw const HermesMessengerException(
                HermesMessengerFailure.inconsistentRemoteEvent,
              );
            }
            return HermesPendingOutboxItem(
              outboxId: item.id,
              channelId: channel.channelId,
              localMessageId: binding.localMessageId,
              clientMessageId: clientMessageId,
              text: message.content,
              retryCount: item.retryCount,
              lastAttemptAt: item.lastAttemptAt,
              nextAttemptAt: item.nextAttemptAt,
            );
          })
          .toList(growable: false);
      return HermesGatewayDeliverySnapshot(
        gatewayId: gateway.gatewayId,
        localDeviceId: gateway.localDeviceId,
        receiveCursor: gateway.receiveCursor,
        acknowledgedCursor: gateway.acknowledgedCursor,
        pendingItems: List.unmodifiable(pending),
      );
    });
  }

  @override
  Future<HermesGatewayRecoverySnapshot?> loadGatewayRecovery(
    String gatewayId,
  ) => _inboundStore.loadGatewayRecovery(gatewayId);

  @override
  Stream<HermesGatewayRecoverySnapshot?> watchGatewayRecovery(
    String gatewayId,
  ) => _inboundStore.watchGatewayRecovery(gatewayId);

  @override
  Future<HermesGatewayRecoverySnapshot> adoptRecipient(
    HermesRecipientAdoption adoption,
  ) => _inboundStore.adoptRecipient(adoption);

  @override
  Future<HermesGatewayRecoverySnapshot> persistNormalRealPage(
    HermesRecoveryRealPage page, {
    HermesRemoteEventQuarantine? quarantine,
  }) => _inboundStore.persistNormalRealPage(page, quarantine: quarantine);

  /// Scope receipt authority to this gateway's serialized authenticated apply.
  /// Other gateways and legacy recovery calls retain their own failure policy.
  Future<T> withRemoteEventQuarantine<T>(
    String gatewayId,
    HermesRemoteEventQuarantine quarantine,
    Future<T> Function() apply,
  ) => _inboundStore.withRemoteEventQuarantine(gatewayId, quarantine, apply);

  @override
  Future<void> projectIndependentChannelEvents(
    HermesRecoveryRealPage page, {
    Set<String> blockedChannels = const {},
  }) => _inboundStore.projectIndependentChannelEvents(
    page,
    blockedChannels: blockedChannels,
  );

  @override
  Future<HermesGatewayRecoverySnapshot> persistNormalGap(
    HermesRecoveryGapPage page,
  ) => _inboundStore.persistNormalGap(page);

  @override
  Future<HermesGatewayRecoverySnapshot> persistRepairRealPage(
    HermesRecoveryRealPage page,
  ) => _inboundStore.persistRepairRealPage(page);

  @override
  Future<HermesGatewayRecoverySnapshot> persistRepairGap(
    HermesRecoveryGapPage page, {
    required int? lastRealCursor,
  }) => _inboundStore.persistRepairGap(page, lastRealCursor: lastRealCursor);

  @override
  Future<HermesGatewayRecoverySnapshot> confirmExactAcknowledgement(
    HermesRecoveryFence fence, {
    required int acknowledgedCursor,
  }) => _inboundStore.confirmExactAcknowledgement(
    fence,
    acknowledgedCursor: acknowledgedCursor,
  );

  @override
  Future<HermesGatewayRecoverySnapshot> blockRecovery(
    HermesRecoveryFence fence, {
    required HermesRecoveryState state,
  }) => _inboundStore.blockRecovery(fence, state: state);

  @override
  Future<void> quarantineRestoredCandidate() =>
      _inboundStore.quarantineRestoredCandidate();

  @override
  Future<void> applyTopologySnapshot(HermesTopologySnapshot snapshot) =>
      _topologyStore.applyTopologySnapshot(snapshot);

  @override
  Future<void> applyRelayAvailabilityLoss(HermesRelayAvailabilityLoss loss) =>
      _topologyStore.applyRelayAvailabilityLoss(loss);

  @override
  Future<HermesOutboxClaimBatch> claimEligibleOutboxAttempts(
    String gatewayId, {
    int maxAttempts = 4,
    Set<String> excludedChannelIds = const {},
  }) async {
    return _claimObservedOutboxAttempts(
      gatewayId,
      maxAttempts: maxAttempts,
      excludedChannelIds: excludedChannelIds,
    );
  }

  @override
  Future<bool> finishOutboxAttempt(
    HermesOutboxAttemptFence fence,
    HermesOutboxOutcome outcome,
  ) => _settleSendWithAnalytics(
    fence,
    acceptance: outcome.kind == HermesOutboxOutcomeKind.accepted
        ? outcome.acceptance
        : null,
    releaseClaim: true,
    settle: () => _finishOutboxAttempt(fence, outcome),
  );

  Future<bool> _settleSendWithAnalytics(
    HermesOutboxAttemptFence fence, {
    required HermesOutboxAcceptance? acceptance,
    required bool releaseClaim,
    required Future<bool> Function() settle,
  }) async {
    // Counting reads around the settlement instead of wrapping it in another
    // transaction: the outbox fence stays exactly as it was, and a rare race
    // can only cost one telemetry count.
    final item = acceptance == null
        ? null
        : await (_db.select(_db.hermesOutboxItems)
                ..where((table) => table.id.equals(fence.outboxId)))
              .getSingleOrNull();
    final settled = await settle();
    // Media may already have settled through its socket echo. Count only
    // an exact durable acceptance, never a failed or stale settlement.
    final binding = acceptance == null || settled || item != null
        ? null
        : await (_db.select(_db.hermesMessageBindings)..where(
                (table) => table.localMessageId.equals(fence.localMessageId),
              ))
              .getSingleOrNull();
    final accepted =
        acceptance != null &&
        (settled ||
            (binding?.clientMessageId == fence.clientMessageId &&
                binding?.relayMessageId == acceptance.relayMessageId &&
                binding?.eventId == acceptance.eventId &&
                binding?.sequence == acceptance.sequence));
    final countAccepted =
        accepted && item?.state != HermesOutboxState.cancelled;
    final claim = _analyticsSendClaims[fence.outboxId];
    if (countAccepted &&
        claim?.localMessageId == fence.localMessageId &&
        claim?.clientMessageId == fence.clientMessageId) {
      _analyticsSendClaims.remove(fence.outboxId);
      runDetachedAction(
        event: LogEvents.analyticsEngagementRpcDegraded,
        action: () async => onLocalSendAccepted?.call(),
      );
    } else if (settled && releaseClaim) {
      _analyticsSendClaims.remove(fence.outboxId);
    }
    return settled;
  }

  @override
  Future<bool> releaseUnsentOutboxAttempt(
    HermesOutboxAttemptFence fence,
  ) async {
    final released = await _releaseUnsentOutboxAttempt(fence);
    if (released) _analyticsSendClaims.remove(fence.outboxId);
    return released;
  }

  @override
  Future<void> resumeWaitingOutbox(String gatewayId) =>
      _resumeWaitingOutbox(gatewayId);

  @override
  Future<void> recoverInterruptedOutbox() => _recoverInterruptedOutbox();

  @override
  Future<void> retryMessage(int localMessageId) =>
      _admitRetryMessage(localMessageId);

  Future<void> _admitRetryMessage(int localMessageId) {
    _accountAuthority.requireFreshMessageAdmission();
    return _durableQueue(() => _retryMessage(localMessageId));
  }

  @override
  Future<void> cancelMessage(int localMessageId) async {
    await _cancelMessage(localMessageId);
    _analyticsSendClaims.removeWhere(
      (_, claim) => claim.localMessageId == localMessageId,
    );
  }

  @override
  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      _admitSendMessageAgainAsNew(localMessageId);

  Future<HermesQueuedText> _admitSendMessageAgainAsNew(int localMessageId) {
    _accountAuthority.requireFreshMessageAdmission();
    return _durableQueue(() => _sendMessageAgainAsNew(localMessageId));
  }

  /// Reads the retained text identity and current fence without claiming work.
  Future<({HermesOutboxAttemptFence attempt, bool attempting})?>
  loadE2eTextOutboxReply(String gatewayId, String requestId) =>
      _e2eStore.loadE2eTextOutboxReply(gatewayId, requestId);

  @override
  Future<void> markOutboxItemAccepted({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  }) =>
      HermesOutboxReceiptStore(
        _db,
        now: _now,
        validateId: _validateId,
        historyDiagnostics: historyDiagnostics,
      ).markAccepted(
        gatewayId: gatewayId,
        channelId: channelId,
        clientMessageId: clientMessageId,
        relayMessageId: relayMessageId,
        eventId: eventId,
        sequence: sequence,
      );

  @override
  Future<void> applyRemoteEventBatch({
    required String gatewayId,
    required int nextCursor,
    required List<HermesRemoteEvent> events,
  }) => _inboundStore.applyRemoteEventBatch(
    gatewayId: gatewayId,
    nextCursor: nextCursor,
    events: events,
  );

  @override
  Future<void> advanceAcknowledgedCursor({
    required String gatewayId,
    required int cursor,
  }) {
    _validateId(gatewayId);
    if (cursor < 0) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
    return _db.transaction(() async {
      final gateway = await (_db.select(
        _db.hermesGatewayAccounts,
      )..where((table) => table.gatewayId.equals(gatewayId))).getSingleOrNull();
      if (gateway == null) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayNotFound,
        );
      }
      if (cursor > gateway.receiveCursor) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidCursor,
        );
      }
      if (cursor <= gateway.acknowledgedCursor) return;
      await (_db.update(
        _db.hermesGatewayAccounts,
      )..where((table) => table.id.equals(gateway.id))).write(
        HermesGatewayAccountsCompanion(
          acknowledgedCursor: Value(cursor),
          updatedAt: Value(_now()),
        ),
      );
    });
  }

  Future<void> _requireConversationSendAllowed(int id) async {
    if (await _conversationSendBlocked(id)) {
      throw const HermesMessengerException(
        HermesMessengerFailure.channelUnavailable,
      );
    }
  }

  void _validateId(String value) {
    if (value.isEmpty || value.runes.length > hermesMaximumIdCharacters) {
      throw const HermesMessengerException(HermesMessengerFailure.invalidId);
    }
  }

  void _validateCanonicalUuid(String value) {
    if (!_canonicalUuidPattern.hasMatch(value)) {
      throw const HermesMessengerException(HermesMessengerFailure.invalidId);
    }
  }

  void _validateRecoveryCursor(int value, {bool positive = false}) {
    if (value < (positive ? 1 : 0) || value > hermesMaximumRecoveryCursor) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
  }

  void _validateDisplayName(String value) {
    if (value.isEmpty || value.runes.length > hermesMaximumIdCharacters + 55) {
      throw const HermesMessengerException(HermesMessengerFailure.invalidId);
    }
  }

  void _validateText(String text) {
    if (text.isEmpty || text.runes.length > hermesMaximumTextCharacters) {
      throw const HermesMessengerException(HermesMessengerFailure.invalidText);
    }
  }

  Future<Conversation> _requireHermesConversation(
    int conversationId, {
    bool allowDeleted = false,
  }) => _context.requireHermesConversation(
    conversationId,
    allowDeleted: allowDeleted,
  );
}
