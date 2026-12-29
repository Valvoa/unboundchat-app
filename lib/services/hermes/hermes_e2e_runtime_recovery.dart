// SPDX-License-Identifier: MIT
part of 'hermes_e2e_runtime.dart';

extension _HermesE2eRecovery on HermesE2eRuntime {
  Future<void> _deferEventBatch(
    String id,
    Map<String, dynamic> state,
    List<Map<String, dynamic>> payloads,
  ) async {
    requireCurrent();
    if (state['appScope'] == null) return;
    final saved = await repository.loadGatewayRecovery(id);
    if (saved == null || !saved.isReady) protocolFail('recovery_blocked');
    final deferred = protocolMap(
      state['deferredEvents'] ?? <String, dynamic>{},
    );
    for (final p in payloads) {
      requireCurrent();
      final event = protocolMap(p['body']);
      if (event['sequence'] > saved.receiveCursor) {
        deferred[event['eventId'] as String] = event;
      }
    }
    if (deferred.isNotEmpty) state['deferredEvents'] = deferred;
  }

  Future<void> _applyEvents(
    String id,
    SecureProtocolStore store,
    Map<String, dynamic> p,
    HermesE2eTransport transport,
  ) async {
    final b = protocolMap(p['body']);
    final snapshot = await store.readSnapshot();
    final scope = snapshot['appScope'];
    if (scope == null ||
        p['operation'] == 'events_result' &&
            b['deviceGeneration'] != scope['deviceGeneration']) {
      return;
    }
    final events = p['operation'] == 'event' ? [b] : b['events'] as List;
    final saved = await repository.loadGatewayRecovery(id);
    if (saved == null || !saved.isReady) {
      protocolFail('recovery_blocked');
    }
    if (p['operation'] == 'events_result' && b['kind'] == 'gap') {
      final gap = protocolMap(b['gap']);
      if (gap['throughCursor'] <= saved.receiveCursor) {
        return;
      }
      if (gap['fromExclusive'] != saved.receiveCursor) {
        protocolFail('sequence_gap');
      }
      await repository.persistNormalGap(
        HermesRecoveryGapPage(
          fence: saved.fence,
          fromExclusive: saved.receiveCursor,
          throughCursor: gap['throughCursor'] as int,
          missed: {
            for (final row in gap['missed'] as List? ?? [])
              row['conversationId'] as String: row['messageCount'] as int,
          },
        ),
      );
      return;
    }
    final fresh = events
        .map(protocolMap)
        .indexed
        .where((e) => (e.$2['sequence'] as int) > saved.receiveCursor)
        .toList();
    if (fresh.isEmpty) {
      return;
    }
    if (p['operation'] == 'event') {
      // Live content is durable here, but only authoritative paging grants the
      // app ACK evidence. Hold it until that page commits to the repository.
      await store.transaction((s) async {
        final deferred = protocolMap(
          s['deferredEvents'] ?? <String, dynamic>{},
        );
        deferred[b['eventId'] as String] = b;
        s['deferredEvents'] = deferred;
      });
      return;
    }
    if (fresh.first.$2['sequence'] != saved.receiveCursor + 1) {
      protocolFail('sequence_gap');
    }
    final project = hermesE2eCatchUpProjector(
      id,
      events,
      preview: p['preview'],
      after: saved.receiveCursor,
      acknowledged: saved.acknowledgedCursor,
      snapshot: snapshot,
    );
    final parsed = <HermesRemoteEvent>[];
    for (final (index, e) in fresh) {
      final mediaId = e['metadata']['contentKind'] == 'media'
          ? await _mediaStorageId(
              store,
              e['metadata']['media']['mediaId'] as String,
            )
          : null;
      final event = project(e, mediaId, index);
      if (!await _addEvent(parsed, id, event, saved, store, transport)) break;
    }
    if (parsed.isEmpty) return;
    await repository.persistNormalRealPage(
      HermesRecoveryRealPage(
        fence: saved.fence,
        requestedAfterCursor: saved.receiveCursor,
        nextCursor: parsed.last.sequence,
        events: parsed,
      ),
    );
    _endTypingForAnswers(id, parsed);
    for (final event in parsed.where((e) => e.interrupted)) {
      // Report only after the page commits. Replayed terminal edits never
      // clear a newer run or produce a second interruption diagnostic.
      AppLogger.instance.event(
        LogEvents.apiHermesEventDegraded,
        fields: {
          'stage': LogValue.token('turn_interrupted'),
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'eventId': LogValue.ref(LogRef.opaque(event.eventId)),
          'sequence': LogValue.count(event.sequence),
          'direction': LogValue.name(event.direction),
          'errorRuntimeType': LogValue.errorType(
            const HermesTurnInterruptedException(),
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.hermesTurnInterrupted),
        },
      );
      transientStatus?.accept(
        HermesTransientStatusClear(
          gatewayId: id,
          channelId:
              event.conversation?.address.remoteConversationId ??
              event.channelId,
          turnId: event.clientMessageId ?? event.relayMessageId,
        ),
      );
    }
    await store.transaction((s) async {
      final deferred = protocolMap(s['deferredEvents'] ?? <String, dynamic>{});
      deferred.removeWhere((_, e) => e['sequence'] <= parsed.last.sequence);
      s['deferredEvents'] = deferred;
    });
  }

  /// Adds [event] with its file to [page]; false when a refused piece holds
  /// the file. The page then commits only the events before it; the file and
  /// all later events wait for a page after the relay's wait.
  Future<bool> _addEvent(
    List<HermesRemoteEvent> page,
    String id,
    HermesRemoteEvent event,
    HermesGatewayRecoverySnapshot saved,
    SecureProtocolStore store,
    HermesE2eTransport transport,
  ) async {
    if (event.media != null && _media.downloadHeld(id)) {
      _heldEventPages.add(id);
      return false;
    }
    try {
      page.add(await _receiveMedia(event, saved, store, transport));
      return true;
    } on HermesBlobRateLimited catch (error) {
      _heldEventPages.add(id);
      AppLogger.instance.event(
        LogEvents.apiHermesEventDegraded,
        fields: {
          'stage': LogValue.token('media_download'),
          'reason': LogValue.token('blob_rate_limited'),
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'eventId': LogValue.ref(LogRef.uuid(event.eventId)),
          'sequence': LogValue.count(event.sequence),
          if (error.retryAfter case final wait?)
            'retryAfterMs': LogValue.count(wait.inMilliseconds),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(error.errorCode),
        },
      );
      return false;
    }
  }

  /// Ends the typing row of each chat an agent message or edit in the
  /// committed [events] answered. Interruptions clear only their own turn.
  void _endTypingForAnswers(String id, List<HermesRemoteEvent> events) {
    final answered = {
      for (final event in events)
        if (event.direction == HermesMessageDirection.inbound &&
            !event.interrupted &&
            (event.text.isNotEmpty ||
                event.prompt != null ||
                event.media != null))
          // The key the chat's status lease watches.
          event.conversation?.address.remoteConversationId ?? event.channelId,
    };
    for (final channelId in answered) {
      transientStatus?.accept(
        HermesTransientStatusClear(gatewayId: id, channelId: channelId),
      );
    }
  }

  /// Paging runs outside the actor's apply callback, so it cannot wait on the
  /// same reader queue it is currently draining. Every page remains bounded.
  Future<void> _catchUpEvents(String id, HermesE2eGateway actor) async {
    final store = actor.transport.protocol.store;
    for (var page = 0; page < 4; page++) {
      final state = await store.readSnapshot();
      final deferred = protocolMap(
        state['deferredEvents'] ?? <String, dynamic>{},
      );
      // A held file download pages again only after the relay's wait.
      if (deferred.isEmpty || _media.downloadHeld(id)) return;
      final saved = await repository.loadGatewayRecovery(id);
      if (saved == null || !saved.isReady) protocolFail('recovery_blocked');
      final before = saved.receiveCursor;
      if (deferred.values.every((e) => e['sequence'] <= before)) {
        await store.transaction((s) async {
          final settled = protocolMap(
            s['deferredEvents'] ?? <String, dynamic>{},
          );
          settled.removeWhere((_, e) => e['sequence'] <= before);
          s['deferredEvents'] = settled;
        });
        return;
      }
      _heldEventPages.remove(id);
      await actor.request('events', {
        'query': {
          'protocolVersion': 3,
          'accept': hermesRelaySupportedCapabilities
              .map((c) => c.wireName)
              .join(','),
          ...protocolMap(state['appScope']),
          'after': before,
          'limit': 100,
        },
      });
      final after = await repository.loadGatewayRecovery(id);
      // A page that stopped at a held file is no gap, even once the wait ended.
      if (after != null && _heldEventPages.remove(id)) return;
      if (after == null || after.receiveCursor <= before) {
        protocolFail('sequence_gap');
      }
    }
  }
}
