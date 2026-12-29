// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/hermes/hermes_relay_providers.dart';
import 'hermes_management_repository.dart';

/// The single admission rule for a relay channel display name.
///
/// Both rename entry points share it. If the chat list admitted a name the
/// settings screen refuses, the relay would answer one surface with a
/// rejection the other never anticipates.
bool isValidHermesChannelDisplayName(String value) =>
    value.isNotEmpty && value.length <= 120;

enum HermesChannelRenameFailure {
  /// The requested name fails the shared display-name rule.
  invalidName,

  /// No account-scoped relay repository is available right now.
  unavailable,

  /// The relay answered, but not with the exact channel and name requested.
  unconfirmed,
}

/// A relay rename that must not be mirrored into local storage.
final class HermesChannelRenameException implements Exception {
  const HermesChannelRenameException(this.failure);

  final HermesChannelRenameFailure failure;

  @override
  String toString() => 'HermesChannelRenameException(${failure.name})';
}

/// Renames one bound relay channel for callers outside the services layer.
abstract interface class HermesChannelRenamer {
  /// Completes only on a relay-confirmed rename; throws on every other
  /// outcome, including a timeout, so no caller can fork the local name.
  Future<void> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  });
}

/// Runs the rename inside one admitted operation lease, closed on all paths.
final class LeasedHermesChannelRenamer implements HermesChannelRenamer {
  const LeasedHermesChannelRenamer(this._remote);

  final HermesManagementRemoteRepository? _remote;

  @override
  Future<void> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) async {
    final remote = _remote;
    if (remote == null) {
      throw const HermesChannelRenameException(
        HermesChannelRenameFailure.unavailable,
      );
    }
    final lease = remote.beginOperation();
    try {
      final channel = await lease.renameChannel(
        gatewayId: gatewayId,
        channelId: channelId,
        displayName: displayName,
      );
      if (channel.gatewayId != gatewayId ||
          channel.channelId != channelId ||
          channel.displayName != displayName) {
        throw const HermesChannelRenameException(
          HermesChannelRenameFailure.unconfirmed,
        );
      }
    } finally {
      lease.close();
    }
  }
}

final hermesChannelRenamerProvider = Provider<HermesChannelRenamer>(
  (ref) => LeasedHermesChannelRenamer(
    ref.watch(hermesManagementRemoteRepositoryProvider),
  ),
);
