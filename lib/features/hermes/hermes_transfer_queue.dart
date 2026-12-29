// SPDX-License-Identifier: MIT
import 'dart:async';

final _hermesQueueTransferOwner = Object();

/// Original account and gateway owner for one local queue operation.
/// Caller UI changes cannot replace the owner of already admitted settlement.
final class HermesQueueTransferOwner {
  HermesQueueTransferOwner({
    required this.gatewayId,
    required this.channelId,
    required this.deviceId,
    required this.deviceGeneration,
    required this.verifyCurrent,
  });

  final String gatewayId;
  final String channelId;
  final String deviceId;
  final String? deviceGeneration;
  final void Function() verifyCurrent;

  static HermesQueueTransferOwner? capture() {
    final owner = Zone.current[_hermesQueueTransferOwner];
    if (owner is! HermesQueueTransferOwner) return null;
    owner.verifyCurrent();
    return owner;
  }

  void requireRoute(
    String expectedGatewayId,
    String expectedChannelId,
    String expectedDeviceId,
    String? expectedDeviceGeneration,
  ) {
    verifyCurrent();
    if (gatewayId != expectedGatewayId ||
        channelId != expectedChannelId ||
        deviceId != expectedDeviceId ||
        deviceGeneration != expectedDeviceGeneration) {
      throw StateError('Hermes queue route changed');
    }
  }
}

Future<T> withHermesOwnedQueue<T>(
  HermesQueueTransferOwner owner,
  Future<T> Function() action,
) async {
  owner.verifyCurrent();
  return runZoned(action, zoneValues: {_hermesQueueTransferOwner: owner});
}
