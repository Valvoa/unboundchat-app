// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/debug_control/debug_control_server.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

void main() {
  test('force-sync payload reports pending work as failure', () {
    final result = SyncResult(
      success: false,
      pushedCount: 2,
      pulledCount: 4,
      conflictCount: 1,
      remainingPendingCount: 5,
      reason: SyncStatusReason.pendingRetry,
      error: SyncStatusReason.pendingRetry.code,
    );

    final payload = debugForceSyncResultPayload(
      result,
      durationMs: 17,
      finalState: SyncState.offline.name,
    );

    expect(payload['success'], isFalse);
    expect(payload['reason'], SyncStatusReason.pendingRetry.code);
    expect(payload['remainingPendingCount'], 5);
    expect(payload['pushed'], 2);
    expect(payload['pulled'], 4);
    expect(payload['conflicts'], 1);
  });
}
