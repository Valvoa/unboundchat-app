// SPDX-License-Identifier: MIT
import '../../../services/e2e/protocol/protocol.dart';

/// Protected, partition-local discovery of the existing boot authority after
/// restart. The checkpoint never authorizes enrollment or changes its expiry.
final class ManualPairingCheckpoint {
  const ManualPairingCheckpoint(this.store, this.slot);

  final SecureProtocolStore store;
  final String slot;

  Future<Map<String, dynamic>?> read() async {
    final record = await store.readRecord();
    final value = record.snapshot?['operations']?[slot];
    if (value == null) return null;
    final saved = protocolMap(value);
    requireHex(saved['operationId'], 16);
    if (saved['candidateToken'] != null) {
      requireHex(saved['candidateToken'], 32);
    }
    return saved;
  }

  Future<void> save(String operationId, {String? candidateToken}) =>
      store.transaction((state) async {
        final operations =
            state.putIfAbsent('operations', () => <String, dynamic>{})
                as Map<String, dynamic>;
        operations[slot] = {
          'operationId': operationId,
          'candidateToken': ?candidateToken,
        };
      });

  Future<void> clear(String operationId) => store.transaction((state) async {
    final operations = state['operations'] as Map<String, dynamic>?;
    // A late cleanup cannot erase the replacement operation's discovery record.
    if (operations?[slot]?['operationId'] == operationId) {
      operations?.remove(slot);
    }
  });
}
