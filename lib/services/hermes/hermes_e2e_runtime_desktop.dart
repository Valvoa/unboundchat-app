// SPDX-License-Identifier: MIT
part of 'hermes_e2e_runtime.dart';

extension _HermesRuntimeDesktop on HermesE2eRuntime {
  Future<MailboxDesktopLivePort> _desktopPort(
    String id, {
    Future<bool> Function()? authenticate,
  }) async {
    final port = await _desktops.putIfAbsent(id, () async {
      try {
        final actor = await gateway(id);
        final protocol = actor.transport.protocol;
        final state = await protocol.store.readSnapshot();
        if (state['activeMembership'] != null ||
            state['deviceChange'] != null) {
          protocolFail('revision_conflict');
        }
        final keys = BindingKeys(
          SecureProtocolStore(
            identity: identity,
            binding: id,
            record: ProtocolRecord.authority,
            requireCurrent: requireCurrent,
          ),
        );
        await keys.activate(
          protocolMap(state['list']),
          state['owner'] as String,
        );
        final device = await keys.publicDevice();
        final hash = state['listHash'] as String;
        _desktopHashes[id] = hash;
        final owner = _gateways[id];
        void current() {
          requireCurrent();
          if (_closed ||
              _membershipCommitting.contains(id) ||
              _desktopHashes[id] != hash ||
              !identical(_gateways[id], owner)) {
            protocolFail('stale_epoch');
          }
        }

        final phone = await keys.recipient();
        final route = protocolMap(_routes[id]);
        final mailbox = await connectDesktop(
          url: route['url'] as String,
          binding: id,
          endpoint: device['id'] as String,
          sign: keys.sign,
          epoch: state['list']['body']['epoch'] as int,
          routing: route['routing'] as String,
        );
        final port = MailboxDesktopLivePort(
          mailbox: mailbox,
          store: protocol.store,
          keys: keys,
          phone: phone,
          pinned: {
            ...protocolMap(state['list']),
            'hash': hash,
            'phone': device,
          },
          requireCurrent: current,
          authenticate: authenticate ?? () async => false,
        );
        try {
          await port.start();
          await port.currentHelp();
          return port;
        } catch (error) {
          port.stopLive();
          rethrow;
        }
      } catch (error) {
        unawaited(_desktops.remove(id));
        AppLogger.instance.event(
          LogEvents.agentDesktopOperationFailed,
          releaseVisible: true,
          error: error,
          fields: {
            'operation': LogValue.token('live_open'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.desktopOperationFailed,
            ),
            ...connectorRefusalFields(error),
          },
        );
        rethrow;
      }
    });
    if (port.isClosed) {
      unawaited(_desktops.remove(id));
      return desktopPort(id, authenticate: authenticate);
    }
    if (authenticate != null) port.authenticate = authenticate;
    return port;
  }
}
