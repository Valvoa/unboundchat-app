// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math';

import '../../storage/secure_storage_service.dart';

enum SyncResetDispatchPhase { dispatching, cleanupPending, settled }

enum SyncResetDispatchStatus {
  buildUnavailable,
  updateRequired,
  accountDeleting,
  staleGeneration,
  capabilityMismatch,
  retryLater,
  signInRequired,
  cleanupDenied,
  permissionDenied,
  requestRejected,
  endpointUnavailable,
  serviceMisconfigured,
  dispatchUnknown,
  cleanupPending,
  settled,
  failed,
}

typedef SyncResetDispatchResult = ({
  SyncResetDispatchStatus status,
  int? resetGeneration,
});

/// The durable authority for exactly one reset. The receipt stays in the
/// journal until the owner of passphrase setup consumes it.
final class SyncResetDispatchIntent {
  const SyncResetDispatchIntent._(
    this.expectedGeneration,
    this.capability,
    this.phase,
  );

  factory SyncResetDispatchIntent.create(int expectedGeneration) {
    if (!_validExpectedGeneration(expectedGeneration)) {
      throw StateError('Invalid expected sync reset generation');
    }
    final random = Random.secure();
    return SyncResetDispatchIntent._(
      expectedGeneration,
      base64Encode(List.generate(32, (_) => random.nextInt(256))),
      SyncResetDispatchPhase.dispatching,
    );
  }

  final int expectedGeneration;
  final String capability;
  final SyncResetDispatchPhase phase;

  int get resetGeneration => expectedGeneration + 1;

  SyncResetDispatchIntent withPhase(SyncResetDispatchPhase phase) =>
      SyncResetDispatchIntent._(expectedGeneration, capability, phase);

  static bool _validExpectedGeneration(int value) =>
      value >= 0 && value < 0x7fffffffffffffff;

  static SyncResetDispatchIntent _decode(String raw) {
    try {
      if (raw.length > 256) throw const FormatException();
      if (jsonDecode(raw) case final Map<String, dynamic> record
          when record.length == 3) {
        // Accept intents persisted before the field was renamed.
        if ((
              record['generation'] ?? record['expected_generation'],
              record['capability'],
              record['phase'],
            )
            case (
              final int generation,
              final String capability,
              final String phase,
            )
            when _validExpectedGeneration(generation) &&
                capability.length == 44) {
          final bytes = base64Decode(capability);
          if (bytes.length == 32 && base64Encode(bytes) == capability) {
            return SyncResetDispatchIntent._(
              generation,
              capability,
              SyncResetDispatchPhase.values.byName(phase),
            );
          }
        }
      }
    } on Object {
      // Decoder errors can contain the serialized capability. The dispatch
      // boundary reports the sanitized error below.
      throw StateError('Invalid sync reset dispatch journal');
    }
    throw StateError('Invalid sync reset dispatch journal');
  }
}

/// Uses the same account-scoped secure storage as the legacy wipe receipt,
/// with a separate key so neither workflow can read the other's record.
final class SyncResetDispatchJournal {
  SyncResetDispatchJournal(this._storage) {
    if (_storage.localDataIdentity.isGuest) {
      throw StateError('Reset journal requires account-scoped storage');
    }
  }

  final SecureStorageService _storage;
  static const key = 'sync_reset_dispatch_journal';

  Future<SyncResetDispatchIntent?> read() async {
    final raw = await _storage.read(key);
    return raw == null ? null : SyncResetDispatchIntent._decode(raw);
  }

  Future<void> write(SyncResetDispatchIntent intent) => _storage.write(
    key,
    jsonEncode({
      'generation': intent.expectedGeneration,
      'capability': intent.capability,
      'phase': intent.phase.name,
    }),
  );

  Future<void> clear() => _storage.delete(key);
}
