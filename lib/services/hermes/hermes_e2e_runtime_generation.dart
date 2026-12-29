// SPDX-License-Identifier: MIT
part of 'hermes_e2e_runtime.dart';

extension HermesGatewayGeneration on HermesE2eRuntime {
  Object _beginGatewayGeneration(String id) {
    _gatewayScopes.remove(id);
    _changeGatewayGeneration(id, active: true);
    final connection = Object();
    _connections[id] = connection;
    return connection;
  }

  void _closeGatewayGenerations() {
    for (final id in _gatewayGenerations.keys.toList()) {
      _changeGatewayGeneration(id);
    }
    unawaited(_gatewayGenerationUpdates.close());
  }

  void _changeGatewayGeneration(String id, {bool active = false}) {
    if (active && (_closed || _stopped.contains(id))) return;
    if (!active && !_gatewayGenerations.containsKey(id)) return;
    if (active) {
      _gatewayGenerations[id] = Object();
    } else {
      _gatewayGenerations.remove(id);
    }
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'operation': LogValue.token('gateway_generation'),
        'gateway': LogValue.ref(LogRef.gateway(id)),
        'state': LogValue.token(active ? 'active' : 'retired'),
      },
    );
    if (!_gatewayGenerationUpdates.isClosed) _gatewayGenerationUpdates.add(id);
  }

  HermesMailboxSession _generationMailbox(
    String id,
    HermesMailboxSession session,
    Object connection,
    void Function() retire,
    void Function(bool?) observed,
  ) {
    return _GenerationMailbox(
      HermesRuntimeMailbox(
        session,
        activity: () {
          if (identical(_connections[id], connection)) {
            _presence[id]?.activity();
          }
        },
        failed: (error) {
          retire();
          observed(error is TimeoutException ? null : false);
        },
      ),
      retire,
    );
  }

  void _observeGatewayScope(String id, dynamic scope) {
    if (scope != null) {
      final revision = (scope['deviceGeneration'], scope['capabilityRevision']);
      final previous = _gatewayScopes[id];
      _gatewayScopes[id] = revision;
      if (previous != null && previous != revision) {
        _changeGatewayGeneration(
          id,
          active: _gatewayGenerations.containsKey(id),
        );
      }
    }
  }
}

/// Mailbox teardown retires evidence before closing its underlying session.
final class _GenerationMailbox implements HermesMailboxSession {
  _GenerationMailbox(this.inner, this.retire);
  final HermesMailboxSession inner;
  final void Function() retire;
  @override
  void send(Map<String, dynamic> frame) => inner.send(frame);
  @override
  Future<Map<String, dynamic>> next() => inner.next();
  @override
  Future<void> publish(List<int> envelope) => inner.publish(envelope);
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => inner.blob(method, file, index, sealed: sealed);
  @override
  Future<void> close() {
    retire();
    return inner.close();
  }
}

/// Old list-sync mailboxes cannot retire the replacement within the same open.
final class _GatewayMailboxGeneration {
  _GatewayMailboxGeneration(this.runtime, this.id, this.connection);
  final HermesE2eRuntime runtime;
  final String id;
  final Object connection;
  Object? _current;

  void retire() {
    if (identical(runtime._connections[id], connection)) {
      runtime._changeGatewayGeneration(id);
    }
  }

  void Function() beginSession() {
    final owner = Object();
    _current = owner;
    if (runtime.gatewayGeneration(id) == null) {
      runtime._changeGatewayGeneration(id, active: true);
    }
    return () {
      if (identical(runtime._connections[id], connection) &&
          identical(_current, owner)) {
        runtime._changeGatewayGeneration(id);
      }
    };
  }
}
