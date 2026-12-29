// SPDX-License-Identifier: MIT
import '../../features/hermes/hermes_messenger.dart';
import '../../features/hermes/hermes_prompt.dart';
import '../../features/hermes/hermes_media.dart';
import '../e2e/protocol/protocol.dart';
import 'hermes_e2e_multipart_preview.dart';
import 'hermes_e2e_payload.dart';
import 'hermes_relay_protocol.dart';
import 'hermes_relay_wire.dart';

/// Keeps the reviewed version on the existing feature/database projection.
HermesRemoteEvent hermesE2eRemoteEvent(
  Map<String, dynamic> event,
  String binding, {
  String? mediaStorageId,
  bool? notificationContinuation,
}) {
  validateHermesE2eEvent(event, binding);
  final copy = protocolMap(parseCanonical(canonical(event)));
  final unfinished = copy['metadata'].remove('unfinished') as String?;
  final interrupted = copy['metadata'].remove('interrupted') == true;
  String? version;
  if (copy['metadata']['contentKind'] == 'prompt') {
    version = copy['metadata']['prompt'].remove('promptVersion') as String;
  }
  final mediaJson = event['metadata']['contentKind'] == 'media'
      ? protocolMap(event['metadata']['media'])
      : null;
  if (mediaJson != null) {
    copy['metadata']['media']['mediaId'] =
        '00000000-0000-4000-8000-000000000000';
  }
  final projected = HermesRelayEventDto.fromVersionedJson(
    copy,
    protocolVersion: 3,
    effectiveCapabilities: {
      ...hermesRelaySupportedCapabilities,
      HermesRelayProtocolCapability.privateMedia,
    }.map((c) => c.wireName).toSet(),
  ).toRemoteEvent();
  final prompt = projected.prompt;
  if (prompt == null &&
      mediaJson == null &&
      !interrupted &&
      unfinished == null &&
      notificationContinuation == null) {
    return projected;
  }
  return HermesRemoteEvent(
    notificationContinuation: notificationContinuation,
    interrupted: interrupted,
    unfinished: unfinished,
    kind: projected.kind,
    channelId: projected.channelId,
    eventId: projected.eventId,
    relayMessageId: projected.relayMessageId,
    sequence: projected.sequence,
    direction: projected.direction,
    text: projected.text,
    createdAt: projected.createdAt,
    conversation: projected.conversation,
    clientMessageId: projected.clientMessageId,
    metadata: projected.metadata,
    media: mediaJson == null
        ? null
        : HermesMediaEvent(
            e2eFileId: mediaStorageId == null,
            mediaId: mediaStorageId ?? mediaJson['mediaId'] as String,
            kind: projected.media!.kind,
            mimeType: projected.media!.mimeType,
            displayName: projected.media!.displayName,
            size: projected.media!.size,
            sha256: projected.media!.sha256,
            deviceId: projected.media!.deviceId,
            deviceGeneration: projected.media!.deviceGeneration,
            capabilityRevision: projected.media!.capabilityRevision,
            responsibility: projected.media!.responsibility,
          ),
    prompt: prompt == null
        ? null
        : HermesPrompt(
            body: prompt.body,
            promptId: prompt.promptId,
            kind: prompt.kind,
            options: prompt.options,
            state: prompt.state,
            ownerEvidence: prompt.ownerEvidence,
            selectedOptionId: prompt.selectedOptionId,
            pendingAnswer: prompt.pendingAnswer,
            promptVersion: version,
            multiSelect: prompt.multiSelect,
          ),
  );
}

/// Projects rows of one authoritative history page in sequence order.
HermesRemoteEvent Function(Map<String, dynamic>, String?, int)
hermesE2eCatchUpProjector(
  String binding,
  List<dynamic> page, {
  required Object? preview,
  required int after,
  required int acknowledged,
  required Map<String, dynamic> snapshot,
}) {
  final continuations = hermesNotificationContinuations(preview, page);
  ({HermesRelayWireException error, StackTrace stack})? firstRefusal;

  HermesRemoteEvent project(
    Map<String, dynamic> event,
    String? mediaStorageId,
    int pageIndex,
  ) {
    try {
      return hermesE2eRemoteEvent(
        event,
        binding,
        mediaStorageId: mediaStorageId,
        notificationContinuation: continuations[pageIndex],
      );
    } on HermesRelayWireException catch (error, stack) {
      if (error.failure != HermesRelayWireFailure.invalidContent ||
          event['metadata']['contentKind'] != 'text' ||
          event['content'] != '') {
        rethrow;
      }
      final eventId = event['eventId'] as String;
      final sequence = event['sequence'] as int;
      if (page.length > 100 ||
          (firstRefusal == null &&
              !_preservesCatchUpReceipts(
                page,
                after,
                acknowledged,
                snapshot,
              )) ||
          page.any((raw) {
            final row = protocolMap(raw);
            final rowSequence = row['sequence'] as int;
            if (row['eventId'] == eventId && rowSequence != sequence) {
              return true;
            }
            final metadata = protocolMap(row['metadata']);
            // Media reception can stage rows before the page transaction. Give
            // no new staging authority past the strict refusal, and preserve
            // the required-media recovery block when a page can reach it.
            return rowSequence > after &&
                metadata['contentKind'] == 'media' &&
                (rowSequence > sequence ||
                    metadata['recipient']['responsibility'] ==
                        'media_required');
          })) {
        rethrow;
      }

      // Substitute an already checked nonempty ID only in the validation copy.
      // This finishes descriptor conversion without projecting any surrogate text.
      late final HermesRemoteEvent checked;
      try {
        checked = hermesE2eRemoteEvent({...event, 'content': eventId}, binding);
      } on ArgumentError {
        Error.throwWithStackTrace(error, stack);
      }
      firstRefusal ??= (error: error, stack: stack);
      return HermesRemoteEvent(
        kind: checked.kind,
        channelId: checked.channelId,
        eventId: checked.eventId,
        relayMessageId: checked.relayMessageId,
        clientMessageId: checked.clientMessageId,
        sequence: checked.sequence,
        direction: checked.direction,
        text: '',
        createdAt: checked.createdAt,
        conversation: checked.conversation,
      );
    }
  }

  return (event, mediaStorageId, continuation) {
    try {
      return project(event, mediaStorageId, continuation);
    } on Object {
      // Strict projection would already have stopped at the first empty row.
      final refusal = firstRefusal;
      if (refusal == null) rethrow;
      Error.throwWithStackTrace(refusal.error, refusal.stack);
    }
  };
}

bool _preservesCatchUpReceipts(
  List<dynamic> page,
  int after,
  int acknowledged,
  Map<String, dynamic> snapshot,
) {
  final receipts = snapshot['quarantinedEvents'] as List? ?? const [];
  if (receipts.isEmpty) return true;
  final epoch = snapshot['list']['body']['epoch'];
  final retainedSequences = <String, int>{
    for (final receipt in receipts)
      if (receipt['epoch'] == epoch)
        receipt['eventId'] as String: receipt['sequence'] as int,
  };
  final possibleWrites = <String>{};
  for (final raw in page) {
    final row = protocolMap(raw);
    final id = row['eventId'] as String;
    final sequence = row['sequence'] as int;
    final retained = retainedSequences[id];
    if (retained != null && retained != sequence) return false;
    if (sequence > after) possibleWrites.add(id);
  }

  // Match quarantineEvent's retention order and cap. Any fresh row can
  // quarantine, and refreshing an older receipt moves it to the end.
  const retention = 128;
  for (var i = receipts.length - 1; i >= 0; i--) {
    final receipt = receipts[i];
    if (receipt['epoch'] != epoch) continue;
    possibleWrites.remove(receipt['eventId']);
    // Count existing newer receipts and writes that could move behind this
    // receipt. An ID already behind it cannot add another receipt there.
    final newer = receipts.length - 1 - i;
    if (receipt['sequence'] > acknowledged &&
        newer + possibleWrites.length >= retention) {
      return false;
    }
  }
  return true;
}
