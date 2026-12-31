// SPDX-License-Identifier: MIT
import 'hermes_media_android_export_port.dart';
import 'dart:convert';
import 'dart:typed_data';

import '../../core/database/tables.dart';
import 'hermes_messenger.dart';
import 'hermes_recovery.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';

export '../../core/database/tables.dart'
    show
        HermesMediaAssetState,
        HermesMediaKind,
        HermesMediaLocalDisposition,
        HermesMediaResponsibility,
        HermesMediaReasonCode,
        HermesMessageDirection;

/// The stock per-file ceiling; streaming records remain independently bounded.
const hermesMediaMaximumBytes = 25 * 1024 * 1024;

/// How many files one composer may stage before a send.
///
/// The wire carries exactly one file per message, so a staged batch is N
/// messages, not an album; this only bounds how many the composer holds open
/// in the encrypted vault at once.
const hermesMediaDraftsMaximum = 10;

/// Exact local identity used by every publication, read and deletion fence.
final class HermesMediaAssetVersion {
  const HermesMediaAssetVersion(this.assetId, this.generation);

  final String assetId;
  final int generation;

  void validate() {
    if (!RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(assetId) ||
        generation < 1 ||
        generation > hermesMaximumSafeCursor) {
      throw const FormatException('Invalid media asset identity');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is HermesMediaAssetVersion &&
      other.assetId == assetId &&
      other.generation == generation;

  @override
  int get hashCode => Object.hash(assetId, generation);
}

/// Metadata known before the source is opened; a digest may be learned at EOF.
final class HermesMediaStoreIntent {
  static const maximumNameRunes = 255;
  static const imageMimeTypes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/avif',
  };

  const HermesMediaStoreIntent({
    required this.version,
    required this.direction,
    required this.kind,
    required this.mimeType,
    required this.displayName,
    required this.size,
    this.expectedSha256,
  });

  final HermesMediaAssetVersion version;
  final HermesMessageDirection direction;
  final HermesMediaKind kind;
  final String mimeType;
  final String displayName;
  final int size;
  final String? expectedSha256;

  void validate() {
    version.validate();
    final digest = expectedSha256;
    final compatible = switch (kind) {
      HermesMediaKind.image => imageMimeTypes.contains(mimeType),
      HermesMediaKind.video => mimeType.startsWith('video/'),
      HermesMediaKind.audio ||
      HermesMediaKind.voice => mimeType.startsWith('audio/'),
      HermesMediaKind.document =>
        mimeType.startsWith('text/') || mimeType.startsWith('application/'),
    };
    if (!compatible ||
        size < 1 ||
        size > hermesMediaMaximumBytes ||
        (digest != null && !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) ||
        displayName.isEmpty ||
        displayName.runes.length > maximumNameRunes ||
        utf8.encode(displayName).length > 1024 ||
        utf8.decode(utf8.encode(displayName)) != displayName ||
        displayName == '.' ||
        displayName == '..' ||
        displayName.contains(RegExp(r'[\x00-\x1f\x7f/\\]')) ||
        !RegExp(
          r'^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$',
        ).hasMatch(mimeType) ||
        mimeType.length > 127) {
      throw const FormatException('Invalid media metadata');
    }
  }
}

/// Local encrypted-file facts. No device key or absolute path leaves storage.
final class HermesStoredMedia {
  const HermesStoredMedia({
    required this.version,
    required this.direction,
    required this.kind,
    required this.mimeType,
    required this.displayName,
    required this.state,
    required this.size,
    required this.sha256,
    required this.ciphertextSize,
    required this.ciphertextSha256,
    this.reasonCode,
    this.firstPlayedAt,
  });

  final HermesMediaAssetVersion version;
  final HermesMessageDirection direction;
  final HermesMediaKind kind;
  final String mimeType;
  final String displayName;
  final HermesMediaAssetState state;
  final int? size;
  final String? sha256;
  final int? ciphertextSize;
  final String? ciphertextSha256;
  final HermesMediaReasonCode? reasonCode;

  /// When the message link this projection came from was first played here.
  ///
  /// Only the per-message projection carries it; an asset read on its own has
  /// no single link row to answer for, and leaves it null.
  final DateTime? firstPlayedAt;

  /// Whether this attachment still deserves a "not played yet" marker.
  ///
  /// Own outbound voice is born played — it was recorded on this device a
  /// moment earlier — so the send side needs no write path of its own.
  bool get played =>
      direction == HermesMessageDirection.outbound || firstPlayedAt != null;
}

/// Registered write ownership. Cancellation cannot release unsettled source I/O.
abstract interface class HermesMediaWriteOperation {
  Future<HermesStoredMedia> write(Stream<List<int>> plaintext);
  Future<void> close();
  void requestCancel();
  Future<void> get settled;
}

/// A verified stream and a separate lifetime hold for its actual consumer.
abstract interface class HermesMediaReadLease {
  HermesMediaAssetVersion get version;
  int get size;
  String get sha256;
  Stream<List<int>> get plaintext;
  void requestCancel();
  Future<void> get settled;
  Future<void> close();
}

/// Encrypted storage and scoped native-consumer access for Hermes media.
abstract interface class HermesMediaVaultPort {
  /// Owns a temporary plaintext file until the native consumer actually settles.
  /// With [version], authenticates and copies that asset before invoking action.
  /// Cancellation asks the consumer to stop; it never deletes an in-use source.
  Future<T> withTemporaryFile<T>({
    HermesMediaAssetVersion? version,
    required String extension,
    required void Function() onCancel,
    required Future<T> Function(String path) action,
  });

  /// Rebinds unsaved receive work only while the old asset has no I/O owner.
  Future<HermesMediaReceipt?> replaceUnsavedReceiptAsset(
    HermesMediaReceipt receipt,
  );

  Future<HermesMediaWriteOperation> beginStore(HermesMediaStoreIntent intent);
  Future<HermesMediaReadLease> openVerifiedRead(
    HermesMediaAssetVersion version,
  );

  /// Returns one asset's whole verified plaintext without a caller-held lease.
  ///
  /// Verification is exactly [openVerifiedRead]'s: envelope, record order,
  /// every authentication tag and the recorded plaintext and ciphertext
  /// digests and sizes. The cipher runs off the calling isolate, so a viewer
  /// can decode a full-size asset without blocking frames; the call is bounded
  /// by [hermesMediaMaximumBytes] and yields nothing once this vault is no
  /// longer the current one.
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version);

  /// Backup preparation writes a separate encrypted candidate; it grants no
  /// active message or transfer ownership. The candidate SQL row precedes this.
  Future<HermesStoredMedia> stageRestoredFile({
    required String operationToken,
    required HermesStoredMedia asset,
    required Stream<List<int>> plaintext,
  });
  Future<void> recover();
  Future<void> collectUnused();
  void requestStop();
  Future<void> quiesce();
}

/// An alias of the existing concrete messenger repository, not a second owner.
abstract interface class HermesMediaStorageRepository {
  /// Resolves one displayed file across upload and exact receipt rows.
  Stream<HermesStoredMedia?> watchMessageMedia(int localMessageId);
  Stream<List<HermesPendingMediaFile>> watchPendingMedia(int conversationId);

  Future<HermesStoredMedia?> readMediaAsset(HermesMediaAssetVersion version);
  Stream<HermesStoredMedia?> watchMediaAsset(HermesMediaAssetVersion version);

  /// Records the first local playback of one received asset.
  ///
  /// Idempotent by construction: a single UPDATE that only ever fires while
  /// the stamp is still NULL, so a replay — or a second widget showing the
  /// same asset — cannot move the recorded moment. Unknown assets are a no-op.
  Future<void> markMediaFirstPlayed(HermesMediaAssetVersion version);

  /// Binds private SQL mutation callbacks to their sole lifetime-owning caller.
  HermesMediaVaultPort createMediaVault({
    required LocalDataIdentity identity,
    required LocalDataWorkAdmissionBarrier admission,
    required LocalDataExportOperationBarrier exports,
    required bool Function() isCurrent,
  });
}

/// A known absent local asset, separate from ownership or partition failures.
final class HermesMediaUnavailableException implements Exception {
  const HermesMediaUnavailableException();
  @override
  String toString() => 'Hermes media is unavailable';
}

/// Relay generations and recipient identity frozen before the first remote call.
final class HermesMediaRemoteIdentity {
  const HermesMediaRemoteIdentity({
    required this.accountGeneration,
    required this.gatewayGeneration,
    required this.deviceId,
    required this.deviceGeneration,
  });

  final String accountGeneration;
  final String gatewayGeneration;
  final String deviceId;
  final String deviceGeneration;

  void validate() {
    for (final id in [
      accountGeneration,
      gatewayGeneration,
      deviceId,
      deviceGeneration,
    ]) {
      HermesMediaAssetVersion(id, 1).validate();
    }
  }

  @override
  bool operator ==(Object other) =>
      other is HermesMediaRemoteIdentity &&
      accountGeneration == other.accountGeneration &&
      gatewayGeneration == other.gatewayGeneration &&
      deviceId == other.deviceId &&
      deviceGeneration == other.deviceGeneration;

  @override
  int get hashCode => Object.hash(
    accountGeneration,
    gatewayGeneration,
    deviceId,
    deviceGeneration,
  );
}

/// A saved media link. Its fence is independent of the ordinary outbox fence.
final class HermesMediaTransfer {
  const HermesMediaTransfer({
    required this.id,
    required this.asset,
    required this.fence,
    required this.mediaActionId,
    required this.relayMediaId,
    required this.identity,
    required this.remoteStartedAt,
    required this.state,
    required this.cancelState,
    required this.restoreQuarantined,
  });

  final int id;
  final HermesStoredMedia asset;
  final int fence;
  final String mediaActionId;
  final String? relayMediaId;
  final HermesMediaRemoteIdentity? identity;
  final DateTime? remoteStartedAt;
  final HermesMediaTransferState state;
  final HermesMediaCancelState cancelState;
  final bool restoreQuarantined;
}

/// In-memory receipt for the first committed remote-start write by these fences.
abstract interface class HermesMediaRemoteStartReceipt {}

/// Media uses the existing message/outbox owner and adds only its exact fences.
abstract interface class HermesMediaTransferRepository {
  Future<bool> requestMediaDecline({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
  });

  Future<List<HermesMediaAcknowledgement>> loadMediaAcknowledgements(
    HermesRecoveryFence recovery,
    int target,
  );
  Future<HermesGatewayRecoverySnapshot> confirmMediaAcknowledgement(
    HermesRecoveryFence recovery,
    int target,
    List<HermesMediaAcknowledgement> acknowledged,
  );

  Future<bool> finishMediaReceipt(
    HermesMediaReceipt receipt, {
    HermesStoredMedia? verified,
    HermesMediaReasonCode? failure,
  });
  Future<HermesMediaReceipt?> prepareMediaReceipt({
    required HermesRecoveryFence recovery,
    required HermesMediaRemoteIdentity identity,
    required HermesRemoteEvent event,
  });

  Stream<Set<String>> watchMediaCancellationGatewayIds();
  Future<List<HermesMediaCancellation>> claimMediaCancellations(
    String gatewayId,
    HermesMediaRemoteIdentity identity,
  );
  Future<bool> finishMediaCancellation(
    HermesMediaCancellation work, {
    required bool cancelled,
  });
  Future<HermesQueuedText> queueMedia({
    required int conversationId,
    required HermesMediaAssetVersion asset,
    String caption = '',
  });
  Future<HermesMediaTransfer?> loadOutboundMedia(int localMessageId);
  Future<HermesMediaTransfer?> prepareOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaRemoteIdentity identity,
  });

  /// Publishes [onFirstWrite] after committing the marker on an exact prepared
  /// upload. An already-present marker never produces another receipt.
  Future<bool> beginMediaRemoteAction(
    HermesOutboxAttemptFence outbox,
    HermesMediaTransfer transfer, {
    void Function(HermesMediaRemoteStartReceipt)? onFirstWrite,
  });

  /// Settles the exact local attempt after its asynchronous owner has ended.
  /// A durable remote-start marker preserves uncertainty and the retry window;
  /// a never-dispatched claim can return to the queue without a penalty.
  /// With [refusedFirstUpload], returns whether the exact claim was refunded
  /// after its upload callback refused before returning to HTTP.
  Future<bool> settleAbandonedOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required DateTime retryAt,
    HermesMediaRemoteStartReceipt? refusedFirstUpload,
  });

  Future<bool> finishOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required HermesMediaTransferState state,
    String? relayMediaId,
    HermesMediaReasonCode? reason,
    HermesOutboxAcceptance? acceptance,
  });
}

/// A cancellation retains the original message and media identities.
final class HermesMediaCancellation {
  const HermesMediaCancellation({required this.outbox, required this.transfer});
  final HermesOutboxAttemptFence outbox;
  final HermesMediaTransfer transfer;
}

/// Authenticated file facts and the event-time recipient, never upload authority.
final class HermesMediaEvent {
  const HermesMediaEvent({
    this.e2eFileId = false,
    required this.mediaId,
    required this.kind,
    required this.mimeType,
    required this.displayName,
    required this.size,
    required this.sha256,
    required this.deviceId,
    required this.deviceGeneration,
    required this.capabilityRevision,
    required this.responsibility,
  });

  final bool e2eFileId;
  final String mediaId;
  final HermesMediaKind kind;
  final String mimeType;
  final String displayName;
  final int size;
  final String sha256;
  final String deviceId;
  final String deviceGeneration;
  final int capabilityRevision;
  final HermesMediaResponsibility responsibility;

  void validate() {
    if (e2eFileId && !RegExp(r'^[0-9a-f]{32}$').hasMatch(mediaId)) {
      throw const FormatException('Invalid encrypted media identity');
    }
    storeIntent(
      HermesMediaAssetVersion(
        e2eFileId ? '00000000-0000-4000-8000-000000000000' : mediaId,
        1,
      ),
    ).validate();
    HermesMediaAssetVersion(deviceId, 1).validate();
    HermesMediaAssetVersion(deviceGeneration, 1).validate();
    if (capabilityRevision < 1 ||
        capabilityRevision > hermesMaximumSafeCursor) {
      throw const FormatException('Invalid media recipient revision');
    }
  }

  HermesMediaStoreIntent storeIntent(HermesMediaAssetVersion version) =>
      HermesMediaStoreIntent(
        version: version,
        direction: HermesMessageDirection.inbound,
        kind: kind,
        mimeType: mimeType,
        displayName: displayName,
        size: size,
        expectedSha256: sha256,
      );

  bool matchesAsset(HermesStoredMedia asset) =>
      asset.kind == kind &&
      asset.mimeType == mimeType &&
      asset.displayName == displayName &&
      asset.size == size &&
      asset.sha256 == sha256;
}

/// One exact recipient/event attempt, independent of the message's upload.
/// Recipient history requests keep their original receipt and attempt fence.
abstract interface class HermesMediaReceiptHistoryRepository {
  /// Only after the coordinator has joined the old physical attempt and I/O.
  /// Recipient retrieval begins a new debt epoch without changing saved
  /// event or asset ownership. Stale tuples keep old debt.
  Future<bool> requestRecipientMediaHistory({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
    required HermesMediaRemoteIdentity identity,
    required HermesMediaAssetVersion assetVersion,
    required void Function() requireCurrent,
  });
}

final class HermesMediaReceipt {
  const HermesMediaReceipt({
    required this.id,
    required this.asset,
    required this.transferFence,
    required this.recovery,
    required this.identity,
    required this.event,
    required this.localDisposition,
    this.userDeclined = false,
  });
  final bool userDeclined;
  final int id;
  final HermesStoredMedia asset;
  final int transferFence;
  final HermesRecoveryFence recovery;
  final HermesMediaRemoteIdentity identity;
  final HermesRemoteEvent event;
  final HermesMediaLocalDisposition? localDisposition;
}

/// Durable local evidence supplied with exactly one cursor acknowledgement.
final class HermesMediaAcknowledgement {
  const HermesMediaAcknowledgement({
    required this.id,
    required this.transferFence,
    required this.eventId,
    required this.sequence,
    required this.mediaId,
    required this.disposition,
    required this.asset,
    required this.identity,
  });
  final HermesMediaRemoteIdentity identity;
  final int id;
  final int transferFence;
  final String eventId;
  final int sequence;
  final String mediaId;
  final HermesMediaLocalDisposition disposition;
  final HermesStoredMedia asset;

  Map<String, Object?> toJson() => {
    'eventId': eventId,
    'mediaId': mediaId,
    'disposition': disposition.name,
    if (disposition == HermesMediaLocalDisposition.saved) ...{
      'size': asset.size,
      'sha256': asset.sha256,
    } else
      'reason': 'user_declined',
  };
}

/// The one native surface an export hands a file to; never two at once.
///
/// [view] offers the file to another app read-only, without a copy on public
/// storage; it is the only mode that can report `noHandler`, because no
/// installed app may claim the type.
enum HermesMediaExportMode { save, share, view }

/// Native consumers report only verified save or the platform share result.
enum HermesMediaExportResult {
  cancelled,
  saved,
  shared,
  viewed,
  noHandler,
  unconfirmed,
}

/// What one picking round did, counted so a caller can raise exactly one
/// message about every file it refused.
///
/// Counts only: a refused file's name, path and contents stay out of this.
final class HermesMediaPickReport {
  const HermesMediaPickReport({required this.accepted, required this.rejected});

  final int accepted;
  final int rejected;
}

abstract interface class HermesMediaPickerPort {
  /// False when the platform cannot prove external-copy integrity and ownership.
  bool get canExport;
  bool get canSave;
  bool get canShare;

  /// Selects one or more files and imports each into the encrypted vault.
  ///
  /// [use] is invoked once per accepted file, in pick order, and its future is
  /// that file's vault hold: the asset cannot be collected until it completes.
  /// Several holds are live at once, so the next file is offered without
  /// waiting for the previous [use] to return.
  ///
  /// A file that is too large, unsupported or fails to import is counted, never
  /// thrown: one bad selection must not discard the rest of the batch.
  /// [onReport] fires exactly once, after the last hand-off and before any hold
  /// is released, so the caller can report every refusal in a single message.
  ///
  /// The returned future completes once every hold has been released.
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  });

  /// Imports in-memory plaintext with the same validated vault hold as picks.
  ///
  /// [use] owns the asset until its future completes, including failed sends
  /// retained in the draft tray. No plaintext temporary file is needed.
  Future<void> importBytesAndUse({
    required Uint8List bytes,
    required String name,
    required String mimeType,
    required HermesMediaKind kind,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
  });

  /// One held asset's verified plaintext, for an in-composer preview.
  ///
  /// Delegates to [HermesMediaVaultPort.readVerifiedBytes], so the cipher runs
  /// off the calling isolate and no plaintext copy is ever written to disk.
  Future<Uint8List> readDraftBytes(HermesMediaAssetVersion version);

  /// Hands one stored asset to [mode]'s native surface.
  ///
  /// Desktop context Save uses [promptIfUnconfigured] to request a dialog
  /// unless the destination policy has a configured folder. [onSaved] receives
  /// a UI-only path after output integrity and current ownership are verified;
  /// it is never a diagnostic field.
  ///
  /// [HermesMediaExportMode.view] answers
  /// [HermesMediaExportResult.noHandler] rather than throwing wherever the
  /// platform has no read-only hand-off — every platform but Android, and an
  /// Android device with no app for the type — so the caller can offer the
  /// ordinary save/share menu instead.
  Future<HermesMediaExportResult> export({
    required HermesStoredMedia asset,
    required HermesMediaExportMode mode,
    required bool Function() isCurrent,
    HermesMediaExportScope? scope,
    bool promptIfUnconfigured = false,
    void Function(String path)? onSaved,
  });
}

/// Desktop paths enter the same validated, held-vault staging as native picks.
abstract interface class HermesMediaDropPort {
  Future<void> drop({
    required List<String> paths,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  });
}

/// Recorder status contains no model/transcription state; Hermes owns transcription.
enum HermesVoiceState {
  idle,
  starting,
  recording,
  importing,
  noSpeech,
  permissionDenied,
  interrupted,
}

abstract interface class HermesVoiceRecorderPort {
  void stop();
  void cancel();

  /// Whether the microphone may be opened, asked before a take is started.
  ///
  /// A hold-to-record composer has to answer "may I record?" before it paints
  /// anything, and a denial has its own message; probing here keeps that
  /// outcome distinct from a take that started and then failed.
  Future<bool> hasPermission();

  /// Normalised microphone loudness (0..1) of the take in flight.
  ///
  /// Presentation only — no take depends on a listener existing, so a composer
  /// that draws no waveform simply never subscribes.
  Stream<double> get amplitudeChanges;

  /// Records until [stop] or [cancel]. [onMaxDuration] reports the recorder's
  /// own hard limit so a host timer and the recorder cannot disagree about it.
  Future<void> record({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required void Function(HermesVoiceState) onState,
    required Future<void> Function(HermesStoredMedia) use,
    void Function()? onMaxDuration,
  });
}

/// Exact current-recipient work that blocks the contiguous message prefix.
final class HermesPendingMediaFile {
  const HermesPendingMediaFile({
    required this.receiptId,
    this.transferring = false,
    this.settling = false,
    required this.transferFence,
    required this.gatewayId,
    required this.asset,
  });
  final bool transferring;

  /// Verified receipt awaiting attachment to the safe event prefix.
  ///
  /// A stopped transfer alone cannot distinguish this from retryable failure.
  final bool settling;
  final int receiptId;
  final int transferFence;
  final String gatewayId;
  final HermesStoredMedia asset;
}
