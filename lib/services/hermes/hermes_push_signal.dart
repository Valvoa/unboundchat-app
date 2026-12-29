// SPDX-License-Identifier: MIT
/// Content-free, platform-neutral relay wake and navigation hints.
library;

const int _maximumSafeInteger = 9007199254740991;
const int _maximumRelayIdCharacters = 200;

enum HermesPushSignalKind { wake, tap, resync }

/// A content-free native wake, notification tap, or full-resync hint.
final class HermesPushSignal {
  const HermesPushSignal.wake({
    required this.eventType,
    required this.gatewayId,
    required this.channelId,
    required this.eventId,
    required this.cursor,
    this.nativeRecordNonce,
    this.e2e = false,
  }) : kind = HermesPushSignalKind.wake;

  const HermesPushSignal.tap({
    required this.eventType,
    required this.gatewayId,
    required this.channelId,
    required this.eventId,
    required this.cursor,
    this.nativeRecordNonce,
    this.e2e = false,
  }) : kind = HermesPushSignalKind.tap;

  const HermesPushSignal.resync({this.nativeRecordNonce})
    : kind = HermesPushSignalKind.resync,
      eventType = null,
      gatewayId = null,
      channelId = null,
      eventId = null,
      cursor = null,
      e2e = false;

  final HermesPushSignalKind kind;
  final String? eventType;
  final String? gatewayId;
  final String? channelId;
  final String? eventId;
  final int? cursor;

  /// Explicit mailbox transport authority, preserved through the native ACK.
  final bool e2e;

  /// Original native record identity; never relay or transfer authority.
  final String? nativeRecordNonce;

  String get coalescingKey => kind == HermesPushSignalKind.resync
      ? 'resync'
      : '${e2e ? 'e2e_v1\u0000' : ''}$eventType\u0000$gatewayId\u0000$channelId\u0000$eventId\u0000$cursor';

  Map<String, Object> toPlatformMap() {
    if (kind == HermesPushSignalKind.resync) {
      return const {'type': 'resync'};
    }
    return {
      'type': kind.name,
      'event_type': eventType!,
      'gateway_id': gatewayId!,
      'channel_id': channelId!,
      'event_id': eventId!,
      'cursor': cursor!.toString(),
      if (e2e) 'transport': 'e2e_v1',
    };
  }

  static HermesPushSignal? fromPlatform(Object? value) {
    final map = _stringKeyedMap(value);
    if (map == null) return null;
    final type = map['type'];
    if (type == 'resync' && map.length == 1) {
      return const HermesPushSignal.resync();
    }
    final kind = switch (type) {
      'wake' => HermesPushSignalKind.wake,
      'tap' => HermesPushSignalKind.tap,
      _ => null,
    };
    final e2e = map['transport'] == 'e2e_v1';
    if (kind == null || map.length != (e2e ? 7 : 6)) return null;
    const expectedKeys = {
      'type',
      'event_type',
      'gateway_id',
      'channel_id',
      'event_id',
      'cursor',
    };
    if (!map.keys.toSet().containsAll(expectedKeys)) return null;
    final eventType = _validId(map['event_type']);
    final gatewayId = _validId(map['gateway_id']);
    final channelId = _validId(map['channel_id']);
    final eventId = _validId(map['event_id']);
    final cursor = _safeInteger(map['cursor']);
    if (eventType != 'unbound_relay_event' ||
        gatewayId == null ||
        channelId == null ||
        eventId == null ||
        cursor == null) {
      return null;
    }
    if (e2e && !_validE2eHint(gatewayId, channelId, eventId, cursor) ||
        !e2e && channelId == 'e2e') {
      return null;
    }
    return kind == HermesPushSignalKind.wake
        ? HermesPushSignal.wake(
            eventType: eventType,
            gatewayId: gatewayId,
            channelId: channelId,
            eventId: eventId,
            cursor: cursor,
            e2e: e2e,
          )
        : HermesPushSignal.tap(
            eventType: eventType,
            gatewayId: gatewayId,
            channelId: channelId,
            eventId: eventId,
            cursor: cursor,
            e2e: e2e,
          );
  }

  @override
  bool operator ==(Object other) =>
      other is HermesPushSignal &&
      other.kind == kind &&
      other.eventType == eventType &&
      other.gatewayId == gatewayId &&
      other.channelId == channelId &&
      other.eventId == eventId &&
      other.cursor == cursor &&
      other.e2e == e2e &&
      other.nativeRecordNonce == nativeRecordNonce;

  @override
  int get hashCode => Object.hash(
    kind,
    eventType,
    gatewayId,
    channelId,
    eventId,
    cursor,
    e2e,
    nativeRecordNonce,
  );
}

Map<String, Object?>? _stringKeyedMap(Object? value) {
  if (value is! Map<Object?, Object?>) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) return null;
    result[entry.key! as String] = entry.value;
  }
  return result;
}

String? _validId(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      value.runes.length > _maximumRelayIdCharacters) {
    return null;
  }
  return value;
}

int? _safeInteger(Object? value) {
  final parsed = switch (value) {
    int number => number,
    String text => int.tryParse(text),
    _ => null,
  };
  if (parsed == null || parsed < 0 || parsed > _maximumSafeInteger) return null;
  return parsed;
}

bool _validE2eHint(String binding, String channel, String event, int cursor) {
  final parts = event.split(':');
  if (channel != 'e2e' ||
      !RegExp(r'^gw-[A-Za-z0-9_-]{1,80}$').hasMatch(binding) ||
      parts.length != 4 ||
      parts[0] != 'e2e' ||
      !RegExp(r'^[0-9a-f]{32}$').hasMatch(parts[1])) {
    return false;
  }
  final epoch = int.tryParse(parts[2]);
  return epoch != null &&
      epoch > 0 &&
      epoch <= _maximumSafeInteger &&
      parts[2] == epoch.toString() &&
      parts[3] == cursor.toString();
}
