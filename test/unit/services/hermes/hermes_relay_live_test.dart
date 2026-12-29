// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/services/hermes/hermes_relay_live.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

void main() {
  test('strict live frames admit a topology refresh hint', () {
    final frame = HermesRelayLiveFrame.parse(
      {
        'type': 'live',
        'event': {'version': 1, 'type': 'topology_changed'},
      },
      gatewayId: 'gateway-1',
      now: DateTime.utc(2026, 9, 9),
    );

    expect(frame, isA<HermesRelayTopologyChangedFrame>());
  });

  test('strict live frames expose durable and transient variants', () {
    final now = DateTime.utc(2026, 9, 7, 12);
    final expiresAt = now.add(const Duration(seconds: 6));
    final typing =
        HermesRelayLiveFrame.parse(
              _activeFrame('typing', expiresAt),
              gatewayId: 'gateway-1',
              now: now,
            )
            as HermesRelayTransientStatusFrame;
    expect(
      (typing.event as HermesTransientStatusActive).kind,
      HermesTransientStatusKind.typing,
    );
    final working =
        HermesRelayLiveFrame.parse(
              _activeFrame('working', expiresAt),
              gatewayId: 'gateway-1',
              now: now,
            )
            as HermesRelayTransientStatusFrame;
    expect(
      (working.event as HermesTransientStatusActive).kind,
      HermesTransientStatusKind.working,
    );
    expect(
      (HermesRelayLiveFrame.parse(
                '{"type":"live","event":{"version":1,'
                '"type":"transient_status_clear","channelId":"channel-1"}}',
                gatewayId: 'gateway-1',
                now: now,
              )
              as HermesRelayTransientStatusFrame)
          .event,
      isA<HermesTransientStatusClear>(),
    );
    expect(
      (HermesRelayLiveFrame.parse(
                {
                  'type': 'live',
                  'event': {'version': 1, 'type': 'transient_status_reset'},
                },
                gatewayId: 'gateway-1',
                now: now,
              )
              as HermesRelayTransientStatusFrame)
          .event,
      isA<HermesTransientStatusReset>(),
    );
    expect(
      HermesRelayLiveFrame.parse(
        {
          'type': 'event',
          'event': {'sequence': 1},
        },
        gatewayId: 'gateway-1',
        now: now,
      ),
      isA<HermesRelayDurableSignalFrame>(),
    );
  });

  test('v3 active live frames preserve the optional turn ID', () {
    const conversation = '33333333-3333-4333-8333-333333333333';
    final now = DateTime.utc(2026, 9, 7, 12);
    final frame = _activeFrame('typing', now);
    final event = frame['event']! as Map<String, Object?>;
    event
      ..['version'] = 2
      ..['channelId'] = '11111111-1111-4111-8111-111111111111'
      ..['conversationId'] = conversation;
    final withoutId =
        HermesRelayLiveFrame.parse(
              frame,
              gatewayId: 'gateway-1',
              now: now,
              protocolVersion: 3,
            )
            as HermesRelayTransientStatusFrame;
    expect((withoutId.event as HermesTransientStatusActive).turnId, isNull);

    const turnId = 'stock:turn/fixture';
    event['turnId'] = turnId;
    final withId =
        HermesRelayLiveFrame.parse(
              jsonEncode(frame),
              gatewayId: 'gateway-1',
              now: now,
              protocolVersion: 3,
            )
            as HermesRelayTransientStatusFrame;
    expect(
      withId.event,
      isA<HermesTransientStatusActive>()
          .having((hint) => hint.turnId, 'turnId', turnId)
          .having((hint) => hint.channelId, 'channelId', conversation),
    );
  });

  test('invalid v3 turn IDs drop the hint with the invalid shape failure', () {
    final now = DateTime.utc(2026, 9, 7, 12);
    final frame = _activeFrame('typing', now);
    final event = Map<String, Object?>.of(
      frame['event']! as Map<String, Object?>,
    );
    frame['event'] = event;
    event
      ..['version'] = 2
      ..['channelId'] = '11111111-1111-4111-8111-111111111111'
      ..['conversationId'] = '33333333-3333-4333-8333-333333333333';
    for (final value in [null, '', 7, '\ud800', '\udc00', '${'🧵' * 100}a']) {
      event['turnId'] = value;
      expect(
        HermesRelayLiveFrame.parse(
          frame,
          gatewayId: 'gateway-1',
          now: now,
          protocolVersion: 3,
        ),
        isA<HermesRelayDroppedTransientFrame>().having(
          (frame) => frame.failure,
          'failure',
          HermesRelayWireFailure.invalidShape,
        ),
      );
    }
  });

  test('malformed v3 transient hints are dropped instead of escalated', () {
    final now = DateTime.utc(2026, 9, 7, 12);
    final active = _v3ActiveEvent(now);
    expect(
      HermesRelayLiveFrame.parse(
        {'type': 'live', 'event': active},
        gatewayId: 'gateway-1',
        now: now,
        protocolVersion: 3,
      ),
      isA<HermesRelayTransientStatusFrame>(),
    );
    final dropped = <Map<String, Object?>>[
      {...active, 'status': 'paused'},
      {...active, 'expiresAt': 'soon'},
      {...active, 'content': 'private stock phrase'},
      {...active, 'channelId': 'channel-1'},
      {
        'version': 2,
        'type': 'transient_status_clear',
        'channelId': active['channelId'],
      },
      {
        'version': 2,
        'type': 'transient_status_reset',
        'channelId': active['channelId'],
      },
    ];
    for (final event in dropped) {
      expect(
        HermesRelayLiveFrame.parse(
          {'type': 'live', 'event': event},
          gatewayId: 'gateway-1',
          now: now,
          protocolVersion: 3,
        ),
        isA<HermesRelayDroppedTransientFrame>().having(
          (frame) => frame.failure,
          'failure',
          HermesRelayWireFailure.invalidShape,
        ),
        reason: 'an advisory hint must never tear the live socket down',
      );
    }
  });

  test('v3 outer shape, version and topology failures still fail closed', () {
    final now = DateTime.utc(2026, 9, 7, 12);
    final malformed = <Object?>[
      'transient_status',
      {'version': 3, 'type': 'transient_status_reset'},
      {'version': 1, 'type': 'transient_status_reset'},
      {'version': 2, 'type': 'topology_changed'},
      {'version': 2, 'type': 'unknown_hint'},
      {'version': 2, 'type': 'transient_status_paused'},
      {'version': 2, 'type': 'transient_statusX'},
      {'version': 2, 'type': 7},
    ];
    for (final event in malformed) {
      expect(
        () => HermesRelayLiveFrame.parse(
          {'type': 'live', 'event': event},
          gatewayId: 'gateway-1',
          now: now,
          protocolVersion: 3,
        ),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
  });

  test('legacy live frames still drop active status with a turn ID', () {
    final now = DateTime.utc(2026, 9, 7, 12);
    final frame = _activeFrame('typing', now);
    (frame['event']! as Map<String, Object?>)['turnId'] = 'stock:turn/fixture';
    for (final version in [1, 2]) {
      expect(
        HermesRelayLiveFrame.parse(
          frame,
          gatewayId: 'gateway-1',
          now: now,
          protocolVersion: version,
        ),
        isA<HermesRelayDroppedTransientFrame>().having(
          (frame) => frame.failure,
          'failure',
          HermesRelayWireFailure.invalidShape,
        ),
      );
    }
  });

  test('a skewed relay clock still yields a receive-time lifetime', () {
    final now = DateTime.utc(2026, 9, 7, 12);
    final skewed = <DateTime>[
      now.subtract(const Duration(minutes: 5)),
      now.add(const Duration(minutes: 5)),
    ];
    for (final stamp in skewed) {
      final frame =
          HermesRelayLiveFrame.parse(
                _activeFrame('typing', stamp),
                gatewayId: 'gateway-1',
                now: now,
              )
              as HermesRelayTransientStatusFrame;
      final event = frame.event as HermesTransientStatusActive;
      expect(event.kind, HermesTransientStatusKind.typing);
      expect(event.expiresAt, now.add(hermesTransientStatusTtl));
    }
  });

  test('malformed transient hints are dropped instead of escalated', () {
    final now = DateTime.utc(2026, 9, 7, 12);
    final dropped = <Object?>[
      {
        'type': 'live',
        'event': {
          ...(_activeFrame('typing', now)['event'] as Map<String, Object?>),
          'expiresAt': 'soon',
        },
      },
      _activeFrame('thinking aloud', now.add(const Duration(seconds: 6))),
      {
        'type': 'live',
        'event': {
          ...(_activeFrame(
                'working',
                now.add(const Duration(seconds: 6)),
              )['event']
              as Map<String, Object?>),
          'content': 'private stock phrase',
        },
      },
      {
        'type': 'live',
        'event': {'version': 1, 'type': 'transient_status_paused'},
      },
    ];
    for (final frame in dropped) {
      expect(
        HermesRelayLiveFrame.parse(frame, gatewayId: 'gateway-1', now: now),
        isA<HermesRelayDroppedTransientFrame>(),
        reason: 'an advisory hint must never tear the live socket down',
      );
    }
  });

  test('outer shape and topology failures still fail closed', () {
    final now = DateTime.utc(2026, 9, 7, 12);
    final malformed = <Object?>[
      {
        'type': 'live',
        'event': {'version': 2, 'type': 'transient_status_reset'},
      },
      {
        'type': 'live',
        'event': {
          'version': 1,
          'type': 'topology_changed',
          'channelId': 'not-allowed',
        },
      },
      {
        'type': 'live',
        'event': {'version': 1, 'type': 'unknown_hint'},
      },
    ];
    for (final frame in malformed) {
      expect(
        () =>
            HermesRelayLiveFrame.parse(frame, gatewayId: 'gateway-1', now: now),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
  });

  test('raw live JSON is bounded by UTF-8 bytes before decode', () {
    const prefix = '{"type":"event","event":{"padding":"';
    const suffix = '"}}';
    final exact =
        '$prefix${'x'.padRight(hermesRelayMaximumAppJsonBytes - prefix.length - suffix.length, 'x')}$suffix';
    final multibyteOverflow = '$prefix${'é'.padRight(70000, 'é')}$suffix';

    expect(utf8.encode(exact), hasLength(hermesRelayMaximumAppJsonBytes));
    expect(
      HermesRelayLiveFrame.parse(
        exact,
        gatewayId: 'gateway-1',
        now: DateTime.utc(2026, 9, 9),
      ),
      isA<HermesRelayDurableSignalFrame>(),
    );
    expect(multibyteOverflow.length, lessThan(hermesRelayMaximumAppJsonBytes));
    expect(
      utf8.encode(multibyteOverflow).length,
      greaterThan(hermesRelayMaximumAppJsonBytes),
    );
    expect(
      () => HermesRelayLiveFrame.parse(
        multibyteOverflow,
        gatewayId: 'gateway-1',
        now: DateTime.utc(2026, 9, 9),
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test(
    'a clock-skewed hint shows and clears after exactly six seconds',
    () async {
      final now = DateTime.utc(2026, 9, 7, 12);
      final timers = <_ManualTimer>[];
      final store = HermesTransientStatusStore(
        now: () => now,
        timerFactory: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
      );
      final values = <HermesTransientStatus?>[];
      final subscription = store
          .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
          .listen(values.add);
      await _eventually(() => values.isNotEmpty);

      final frame =
          HermesRelayLiveFrame.parse(
                // A relay five minutes behind this device would have expired
                // against the old absolute-timestamp comparison.
                _activeFrame(
                  'typing',
                  now.subtract(const Duration(minutes: 5)),
                ),
                gatewayId: 'gateway-1',
                now: now,
              )
              as HermesRelayTransientStatusFrame;
      store.accept(frame.event);
      await _eventually(() => values.last != null);
      expect(values.last?.kind, HermesTransientStatusKind.typing);
      expect(timers.single.delay, hermesTransientStatusTtl);

      timers.single.fire();
      await _eventually(() => values.last == null);
      await subscription.cancel();
      await store.dispose();
    },
  );

  test('expiry and reset clear state with controlled time', () async {
    var now = DateTime.utc(2026, 9, 7, 12);
    final timers = <_ManualTimer>[];
    final store = HermesTransientStatusStore(
      now: () => now,
      timerFactory: (delay, callback) {
        final timer = _ManualTimer(delay, callback);
        timers.add(timer);
        return timer;
      },
    );
    final values = <HermesTransientStatus?>[];
    final subscription = store
        .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
        .listen(values.add);
    await _eventually(() => values.isNotEmpty);

    store.accept(
      HermesTransientStatusActive(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        kind: HermesTransientStatusKind.typing,
        expiresAt: now.add(const Duration(seconds: 6)),
      ),
    );
    await _eventually(() => values.last != null);
    expect(timers.single.delay, const Duration(seconds: 6));

    final stale = timers.single;
    store.accept(
      HermesTransientStatusActive(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        kind: HermesTransientStatusKind.working,
        expiresAt: now.add(const Duration(seconds: 7)),
      ),
    );
    await _eventually(
      () => values.last?.kind == HermesTransientStatusKind.working,
    );
    stale.fire();
    expect(values.last?.kind, HermesTransientStatusKind.working);

    now = now.add(const Duration(seconds: 7));
    timers.last.fire();
    await _eventually(() => values.last == null);

    store.accept(
      HermesTransientStatusActive(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        kind: HermesTransientStatusKind.typing,
        expiresAt: now.add(const Duration(seconds: 6)),
      ),
    );
    store.accept(const HermesTransientStatusReset(gatewayId: 'gateway-1'));
    await _eventually(() => values.last == null);
    await subscription.cancel();
    await store.dispose();
  });
}

Map<String, Object?> _activeFrame(String status, DateTime expiresAt) => {
  'type': 'live',
  'event': {
    'version': 1,
    'type': 'transient_status',
    'channelId': 'channel-1',
    'status': status,
    'expiresAt': expiresAt.millisecondsSinceEpoch,
  },
};

Map<String, Object?> _v3ActiveEvent(DateTime expiresAt) => {
  'version': 2,
  'type': 'transient_status',
  'channelId': '11111111-1111-4111-8111-111111111111',
  'conversationId': '33333333-3333-4333-8333-333333333333',
  'status': 'typing',
  'expiresAt': expiresAt.millisecondsSinceEpoch,
};

final class _ManualTimer implements Timer {
  _ManualTimer(this.delay, this._callback);

  final Duration delay;
  final void Function() _callback;
  bool _active = true;

  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => _active ? 0 : 1;
}

Future<void> _eventually(bool Function() condition) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('condition did not become true');
}
