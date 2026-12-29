// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/performance/ui_work_context.dart';

enum HermesTransientStatusKind { typing, working }

/// Current short-lived status for one exact relay channel.
final class HermesTransientStatus {
  const HermesTransientStatus({
    required this.gatewayId,
    required this.channelId,
    required this.kind,
    required this.expiresAt,
    this.turnId,
  });

  final String gatewayId;
  final String channelId;
  final HermesTransientStatusKind kind;
  final DateTime expiresAt;
  final String? turnId;
}

sealed class HermesTransientStatusEvent {
  const HermesTransientStatusEvent();
}

final class HermesTransientStatusActive extends HermesTransientStatusEvent {
  const HermesTransientStatusActive({
    required this.gatewayId,
    required this.channelId,
    required this.kind,
    required this.expiresAt,
    this.turnId,
  });

  final String gatewayId;
  final String channelId;
  final HermesTransientStatusKind kind;
  final DateTime expiresAt;
  final String? turnId;
}

final class HermesTransientStatusClear extends HermesTransientStatusEvent {
  const HermesTransientStatusClear({
    required this.gatewayId,
    required this.channelId,
    this.turnId,
  });

  final String gatewayId;
  final String channelId;
  final String? turnId;
}

final class HermesTransientStatusReset extends HermesTransientStatusEvent {
  const HermesTransientStatusReset({required this.gatewayId});

  final String gatewayId;
}

abstract interface class HermesTransientStatusSource {
  Stream<HermesTransientStatusEvent> get events;

  Stream<HermesTransientStatus?> watch({
    required String gatewayId,
    required String channelId,
  });
}

abstract interface class HermesTransientStatusSink {
  void accept(HermesTransientStatusEvent event);

  void clearAll();
}

typedef HermesTransientTimerFactory =
    Timer Function(Duration delay, void Function() callback);

/// Account-scoped, RAM-only store with one bounded timer per active channel.
final class HermesTransientStatusStore
    implements HermesTransientStatusSource, HermesTransientStatusSink {
  HermesTransientStatusStore({
    DateTime Function()? now,
    HermesTransientTimerFactory? timerFactory,
  }) : _now = now ?? DateTime.now,
       _timerFactory = timerFactory ?? Timer.new;

  final DateTime Function() _now;
  final HermesTransientTimerFactory _timerFactory;
  final Map<String, HermesTransientStatus> _statuses = {};
  final Map<String, Timer> _timers = {};
  final Map<String, int> _revisions = {};
  final StreamController<HermesTransientStatusEvent> _events =
      StreamController<HermesTransientStatusEvent>.broadcast(sync: true);
  bool _disposed = false;

  @override
  Stream<HermesTransientStatusEvent> get events => _events.stream;

  @override
  Stream<HermesTransientStatus?> watch({
    required String gatewayId,
    required String channelId,
  }) {
    final key = _key(gatewayId, channelId);
    StreamSubscription<HermesTransientStatusEvent>? subscription;
    late final StreamController<HermesTransientStatus?> controller;
    controller = StreamController<HermesTransientStatus?>(
      onListen: () {
        controller.add(_statuses[key]);
        subscription = _events.stream.listen(
          (event) {
            if (_affects(event, gatewayId, channelId)) {
              controller.add(_statuses[key]);
            }
          },
          onError: controller.addError,
          onDone: controller.close,
        );
      },
      onCancel: () => subscription?.cancel(),
    );
    return controller.stream;
  }

  @override
  void accept(HermesTransientStatusEvent event) =>
      UiWorkContext.measure(UiWorkKind.hermesLiveEvent, () => _accept(event));

  void _accept(HermesTransientStatusEvent event) {
    if (_disposed) return;
    switch (event) {
      case HermesTransientStatusActive():
        _acceptActive(event);
        break;
      case HermesTransientStatusClear():
        if (event.turnId != null &&
            _statuses[_key(event.gatewayId, event.channelId)]?.turnId !=
                event.turnId) {
          return;
        }
        _clear(event.gatewayId, event.channelId, event: event);
        break;
      case HermesTransientStatusReset():
        _resetGateway(event.gatewayId, event: event);
        break;
    }
  }

  void _acceptActive(HermesTransientStatusActive event) {
    final key = _key(event.gatewayId, event.channelId);
    final now = _now();
    if (!event.expiresAt.isAfter(now)) {
      _clear(
        event.gatewayId,
        event.channelId,
        event: HermesTransientStatusClear(
          gatewayId: event.gatewayId,
          channelId: event.channelId,
        ),
      );
      return;
    }
    final revision = (_revisions[key] ?? 0) + 1;
    _revisions[key] = revision;
    _timers.remove(key)?.cancel();
    _statuses[key] = HermesTransientStatus(
      gatewayId: event.gatewayId,
      channelId: event.channelId,
      kind: event.kind,
      expiresAt: event.expiresAt,
      turnId: event.turnId,
    );
    _events.add(event);
    _timers[key] = _timerFactory(event.expiresAt.difference(now), () {
      if (_disposed || _revisions[key] != revision) return;
      _clear(
        event.gatewayId,
        event.channelId,
        event: HermesTransientStatusClear(
          gatewayId: event.gatewayId,
          channelId: event.channelId,
        ),
      );
    });
  }

  void _clear(
    String gatewayId,
    String channelId, {
    required HermesTransientStatusEvent event,
  }) {
    final key = _key(gatewayId, channelId);
    _revisions[key] = (_revisions[key] ?? 0) + 1;
    _timers.remove(key)?.cancel();
    _statuses.remove(key);
    _events.add(event);
  }

  void _resetGateway(
    String gatewayId, {
    required HermesTransientStatusReset event,
  }) {
    final keys = _statuses.entries
        .where((entry) => entry.value.gatewayId == gatewayId)
        .map((entry) => entry.key)
        .toList(growable: false);
    for (final key in keys) {
      _revisions[key] = (_revisions[key] ?? 0) + 1;
      _timers.remove(key)?.cancel();
      _statuses.remove(key);
    }
    _events.add(event);
  }

  @override
  void clearAll() {
    if (_disposed) return;
    final gateways = _statuses.values.map((status) => status.gatewayId).toSet();
    for (final gatewayId in gateways) {
      _resetGateway(
        gatewayId,
        event: HermesTransientStatusReset(gatewayId: gatewayId),
      );
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    clearAll();
    _disposed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _statuses.clear();
    await _events.close();
  }

  bool _affects(
    HermesTransientStatusEvent event,
    String gatewayId,
    String channelId,
  ) => switch (event) {
    HermesTransientStatusActive() =>
      event.gatewayId == gatewayId && event.channelId == channelId,
    HermesTransientStatusClear() =>
      event.gatewayId == gatewayId && event.channelId == channelId,
    HermesTransientStatusReset() => event.gatewayId == gatewayId,
  };

  String _key(String gatewayId, String channelId) =>
      '$gatewayId\u0000$channelId';
}
