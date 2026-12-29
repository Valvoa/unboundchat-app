// SPDX-License-Identifier: MIT
import '../../features/chat/domain/hermes_notification_preview.dart';
import '../e2e/protocol/protocol.dart';
import 'hermes_e2e_payload.dart';
import 'hermes_e2e_mailbox.dart';

/// Independent-engine reader. It can sign mailbox auth and open envelopes, but
/// cannot create keys, write an inbox, ACK content or move a stream cursor.
final class HermesE2ePreviewReader {
  HermesE2ePreviewReader({required this.state, required this.keys});
  final SecureProtocolStore state;
  final BindingKeys keys;

  Future<HermesNotificationPreview?> open(
    List<int> wire, {
    required String envelopeId,
    required String title,
    required bool Function() mayShowContent,
  }) async {
    if (!keys.readOnly) {
      protocolFail('forbidden');
    }
    if (!mayShowContent()) {
      return null;
    }
    requireHex(envelopeId, 16);
    final snapshot = await state.readSnapshot();
    if (snapshot['mode'] != 'e2e_v1') {
      protocolFail('downgrade_refused');
    }
    final list = protocolMap(snapshot['list']);
    if (snapshot['listHash'] != hex(await sha256(canonical(list)))) {
      protocolFail('list_rollback');
    }
    final e = protocolMap(parseCanonical(wire, maxBytes: 600000));
    final device = await keys.publicDevice();
    final payload = protocolMap(
      await openEnvelope(
        e,
        device['id'] as String,
        await keys.recipient(),
        list,
      ),
    );
    final h = protocolMap(e['header']);
    final through = snapshot['streams']?[h['sender']]?['through'] ?? 0;
    if (h['seq'] != through + 1) {
      return null;
    }
    if (h['id'] != envelopeId ||
        h['sender'] != list['body']['connector']['id']) {
      protocolFail('forbidden');
    }
    validateHermesE2ePayload(
      payload,
      sender: h['sender'] as String,
      endpoint: device['id'] as String,
      connector: list['body']['connector']['id'] as String,
      binding: state.binding,
    );
    // Both event eligibility and text come from authenticated content. A push
    // class or encrypted connector preview alone cannot authorize a preview.
    if (payload['operation'] != 'event' || h['notify_class'] == 'silent') {
      return null;
    }
    return _preview(protocolMap(payload['body']), title, mayShowContent);
  }

  /// Reads a bounded contiguous prefix in memory. No delivery ACK or cursor
  /// write is allowed from WorkManager, even when the foreground is asleep.
  /// After unlock, [pending] collects eligible events without a retained push ID.
  Future<HermesNotificationPreview?> fetch(
    HermesMailboxSession mailbox, {
    String? eventId,
    String? channelId,
    int? cursor,
    int? epoch,
    String? endpoint,
    void Function(
      Map<String, dynamic> event,
      int sequence,
      HermesNotificationPreview preview,
    )?
    pending,
    required bool Function() mayShowContent,
  }) async {
    if (!keys.readOnly) protocolFail('forbidden');
    if (!mayShowContent()) return null;
    final snapshot = await state.readSnapshot();
    final list = protocolMap(snapshot['list']);
    if (snapshot['mode'] != 'e2e_v1' ||
        snapshot['listHash'] != hex(await sha256(canonical(list)))) {
      protocolFail('list_rollback');
    }
    final device = await keys.publicDevice();
    if (cursor != null) {
      requireInteger(cursor);
      if (epoch != list['body']['epoch'] || endpoint != device['id']) {
        return null;
      }
    } else if (pending == null && (eventId == null || channelId == null)) {
      protocolFail('invalid_shape');
    }
    final sender = list['body']['connector']['id'] as String;
    final saved = snapshot['streams']?[sender];
    final stream = saved == null
        ? ReplayState(epoch: list['body']['epoch'] as int)
        : ReplayState.fromJson(protocolMap(saved));
    for (var page = 0; page < 4 && mayShowContent(); page++) {
      mailbox.send({
        'type': 'fetch',
        'epoch': list['body']['epoch'],
        'sender': sender,
        'after': stream.through,
        'limit': 32,
      });
      final batch = await mailbox.next();
      exact(batch, ['type', 'envelopes', 'more']);
      if (batch['type'] != 'batch' ||
          batch['envelopes'] is! List ||
          batch['envelopes'].length > 32 ||
          batch['more'] is! bool) {
        protocolFail('invalid_shape');
      }
      for (final raw in batch['envelopes']) {
        final envelope = protocolMap(raw);
        final payload = protocolMap(
          await openEnvelope(
            envelope,
            device['id'] as String,
            await keys.recipient(),
            list,
          ),
        );
        final h = protocolMap(envelope['header']);
        if (h['sender'] != sender) protocolFail('forbidden');
        final result = stream.accept(
          h['epoch'] as int,
          h['seq'] as int,
          h['id'] as String,
          hex(await sha256(canonical(envelope))),
        );
        if (result == 'duplicate') continue;
        if (payload['kind'] == 'delivery_ack') {
          exact(payload, [
            'kind',
            'epoch',
            'sender',
            'through',
            'envelope_id',
            'envelope_hash',
          ]);
          requireInteger(payload['through'], 1);
          requireHex(payload['sender'], 16);
          requireHex(payload['envelope_id'], 16);
          requireHex(payload['envelope_hash'], 32);
          if (payload['epoch'] != h['epoch']) protocolFail('stale_epoch');
          continue;
        }
        validateHermesE2ePayload(
          payload,
          sender: sender,
          endpoint: device['id'] as String,
          connector: sender,
          binding: state.binding,
        );
        if (payload['operation'] != 'event' || h['notify_class'] == 'silent') {
          continue;
        }
        final event = protocolMap(payload['body']);
        final matches =
            pending != null ||
            (cursor != null
                ? h['seq'] == cursor
                : (event['eventId'] == eventId || h['id'] == eventId) &&
                      (event['conversationId'] == channelId ||
                          event['channelId'] == channelId));
        if (matches) {
          // A fresh pin read fences a concurrent rotation or local wipe.
          final latest = await state.readSnapshot();
          if (latest['listHash'] != snapshot['listHash']) return null;
          final preview = _preview(
            event,
            event['conversation']['title'] as String? ?? 'Hermes',
            mayShowContent,
          );
          if (pending == null) return preview;
          if (preview != null) pending(event, h['seq'] as int, preview);
        }
      }
      if (batch['more'] == false) return null;
      // A bounded scan cannot claim an empty mailbox beyond its known prefix.
      if (pending != null && page == 3) protocolFail('limit_exceeded');
    }
    return null;
  }

  HermesNotificationPreview? _preview(
    Map<String, dynamic> event,
    String title,
    bool Function() mayShowContent,
  ) {
    final metadata = protocolMap(event['metadata']);
    final preview = buildHermesNotificationPreview(
      inboundAssistant: event['direction'] == 'hermes_to_app',
      title: title,
      sender: 'Hermes',
      text: event['content'] as String,
      markdown: metadata['textFormat'] == 'markdown',
      promptBody: metadata['contentKind'] == 'prompt'
          ? metadata['prompt']['body'] as String
          : null,
      mediaKind: metadata['contentKind'] == 'media'
          ? metadata['media']['kind'] as String
          : null,
    );
    return mayShowContent() ? preview : null;
  }
}
