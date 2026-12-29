// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../features/hermes/hermes_transient_status.dart';
import 'hermes_relay_wire.dart';
import 'hermes_relay_protocol_v3.dart';

/// Receive-time lifetime of one ephemeral status hint.
///
/// The relay stamps `expiresAt` as `Date.now() + 6_000` in
/// `relay/src/gateway-relay.ts` `handleTyping`, so its absolute value is only
/// meaningful against the RELAY clock. Comparing it to the device clock made
/// the indicator disappear on devices whose clock drifts by a few seconds, so
/// the wire timestamp is validated for shape only and the lifetime is
/// re-anchored to the device's own receive time.
const Duration hermesTransientStatusTtl = Duration(seconds: 6);
const int hermesRelayMaximumAppJsonBytes = 128 * 1024;

/// Strictly parsed durable-wake or ephemeral-status socket frame.
sealed class HermesRelayLiveFrame {
  const HermesRelayLiveFrame();

  factory HermesRelayLiveFrame.parse(
    Object? raw, {
    required String gatewayId,
    required DateTime now,
    int protocolVersion = 2,
  }) {
    final decoded = raw is String ? _decodeLiveJson(raw) : raw;
    final frame = _liveObject(decoded);
    if (frame['type'] == 'event') {
      _liveExactKeys(frame, const {'type', 'event'});
      _liveObject(frame['event']);
      return const HermesRelayDurableSignalFrame();
    }
    if (frame['type'] != 'live') {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    _liveExactKeys(frame, const {'type', 'event'});
    final isV3 = protocolVersion == 3;
    final Map<String, Object?> event;
    try {
      event = isV3
          ? Map<String, Object?>.of(
              HermesRelayV3LiveFrame.fromJson(frame).event,
            )
          : _liveObject(frame['event']);
    } on HermesRelayWireException catch (error) {
      // The strict v3 contract checks a whole hint at once, so a bad
      // transient hint fails here, before the drop below; drop it the same
      // way. Any other v3 or legacy shape failure still fails closed.
      if (!isV3 || !_isV3TransientHint(frame['event'])) rethrow;
      return HermesRelayDroppedTransientFrame(error.failure);
    }
    if (isV3) {
      event['version'] = 1;
      if (event.containsKey('conversationId')) {
        event['channelId'] = event.remove('conversationId');
      }
      event.remove('topologyRevision');
    }
    if (event['version'] != 1) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    final eventType = event['type'];
    if (eventType is String && eventType.startsWith('transient_status')) {
      // An ephemeral status hint is advisory RAM-only decoration. Throwing
      // here reaches the session listener, which routes every parse failure to
      // a socket teardown with reconnect backoff, so a single bad hint must
      // never be allowed to take the live socket down with it. A v3 hint that
      // fails the strict contract above is dropped the same way.
      try {
        return HermesRelayTransientStatusFrame(switch (eventType) {
          'transient_status_reset' => _reset(event, gatewayId),
          'transient_status_clear' => _clear(event, gatewayId),
          'transient_status' => _active(event, gatewayId, now, v3: isV3),
          _ => throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidType,
          ),
        });
        // log-hygiene: ignore the dropped frame is reported by the listener
      } on HermesRelayWireException catch (error) {
        return HermesRelayDroppedTransientFrame(error.failure);
      }
    }
    if (eventType != 'topology_changed') {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    _liveExactKeys(event, const {'version', 'type'});
    return const HermesRelayTopologyChangedFrame();
  }
}

/// A live socket hint that durable event paging may have work.
final class HermesRelayDurableSignalFrame extends HermesRelayLiveFrame {
  const HermesRelayDurableSignalFrame();
}

/// A validated RAM-only transient-status update.
final class HermesRelayTransientStatusFrame extends HermesRelayLiveFrame {
  const HermesRelayTransientStatusFrame(this.event);

  final HermesTransientStatusEvent event;
}

/// A live hint that qualified channel topology may have changed.
final class HermesRelayTopologyChangedFrame extends HermesRelayLiveFrame {
  const HermesRelayTopologyChangedFrame();
}

/// A transient-status hint that failed validation and was discarded.
///
/// Carries only the sanitized wire-failure reason so the session can report it
/// without touching the socket.
final class HermesRelayDroppedTransientFrame extends HermesRelayLiveFrame {
  const HermesRelayDroppedTransientFrame(this.failure);

  final HermesRelayWireFailure failure;
}

/// The transient-status hint types of the v3 `LiveEvent` union.
const _v3TransientHintTypes = {
  'transient_status',
  'transient_status_clear',
  'transient_status_reset',
};

/// Whether a raw v3 live event names itself a transient-status hint.
///
/// Mirrors the legacy order: the event must be an object with the v3 hint
/// version before its type can make a failure droppable. Only the contract's
/// exact hint types qualify; any other type still fails closed.
bool _isV3TransientHint(Object? event) {
  if (event is! Map<String, Object?> || event['version'] != 2) return false;
  return _v3TransientHintTypes.contains(event['type']);
}

HermesTransientStatusReset _reset(
  Map<String, Object?> event,
  String gatewayId,
) {
  _liveExactKeys(event, const {'version', 'type'});
  return HermesTransientStatusReset(gatewayId: _liveId(gatewayId));
}

HermesTransientStatusClear _clear(
  Map<String, Object?> event,
  String gatewayId,
) {
  _liveExactKeys(event, const {'version', 'type', 'channelId'});
  return HermesTransientStatusClear(
    gatewayId: _liveId(gatewayId),
    channelId: _liveId(event['channelId']),
  );
}

HermesTransientStatusActive _active(
  Map<String, Object?> event,
  String gatewayId,
  DateTime now, {
  required bool v3,
}) {
  _liveExactKeys(event, {
    'version',
    'type',
    'channelId',
    'status',
    'expiresAt',
    if (v3 && event.containsKey('turnId')) 'turnId',
  });
  final expiresAtMs = event['expiresAt'];
  if (expiresAtMs is! int ||
      expiresAtMs < 0 ||
      expiresAtMs > 9007199254740991) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidTimestamp,
    );
  }
  late final DateTime stamped;
  try {
    stamped = DateTime.fromMillisecondsSinceEpoch(expiresAtMs, isUtc: true);
  } on ArgumentError {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidTimestamp,
    );
  }
  if (stamped.millisecondsSinceEpoch != expiresAtMs) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidTimestamp,
    );
  }
  final kind = switch (event['status']) {
    'typing' => HermesTransientStatusKind.typing,
    'working' => HermesTransientStatusKind.working,
    _ => throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidType,
    ),
  };
  return HermesTransientStatusActive(
    gatewayId: _liveId(gatewayId),
    channelId: _liveId(event['channelId']),
    kind: kind,
    turnId: event['turnId'] as String?,
    // Receive-time, not the relay stamp: the store shares this device clock,
    // so the hint lives exactly one relay TTL regardless of clock skew.
    expiresAt: now.toUtc().add(hermesTransientStatusTtl),
  );
}

Object? _decodeLiveJson(String raw) {
  if (raw.length > hermesRelayMaximumAppJsonBytes ||
      utf8.encode(raw).length > hermesRelayMaximumAppJsonBytes) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  try {
    return jsonDecode(raw);
  } on FormatException {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
}

Map<String, Object?> _liveObject(Object? value) {
  if (value is! Map) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final object = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    object[entry.key as String] = entry.value;
  }
  return object;
}

void _liveExactKeys(Map<String, Object?> value, Set<String> expected) {
  if (value.keys.toSet().difference(expected).isNotEmpty ||
      expected.difference(value.keys.toSet()).isNotEmpty) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
}

String _liveId(Object? value) {
  if (value is! String || value.isEmpty || value.runes.length > 200) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return value;
}
