// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

void main() {
  test('settings sync result preserves the service reason', () {
    final serviceResult = SyncResult.failureForReason(
      SyncStatusReason.reauthenticationRequired,
    );

    final result = SettingsSyncResult.fromService(serviceResult);

    expect(result.success, isFalse);
    expect(result.reason, SyncStatusReason.reauthenticationRequired);
    expect(result.error, SyncStatusReason.reauthenticationRequired.code);
  });

  test('settings sync result preserves remaining pending work', () {
    final serviceResult = SyncResult(
      success: false,
      reason: SyncStatusReason.pendingRetry,
      error: SyncStatusReason.pendingRetry.code,
      remainingPendingCount: 6,
    );

    final result = SettingsSyncResult.fromService(serviceResult);

    expect(result.success, isFalse);
    expect(result.reason, SyncStatusReason.pendingRetry);
    expect(result.error, SyncStatusReason.pendingRetry.code);
    expect(result.remainingPendingCount, 6);
  });
}
