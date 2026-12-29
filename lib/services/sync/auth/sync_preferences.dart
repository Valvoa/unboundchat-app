// SPDX-License-Identifier: MIT
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../storage/secure_storage_service.dart';
import '../sync_encryption_service.dart' show serializeSyncKeyMaterialMutation;
import '../sync_identity_guard.dart';
import '../sync_scheduler_consent.dart' show readDeviceSyncConsent;

/// Device sync preferences with ownership guards on sync admission and writes.
final class SyncPreferences {
  SyncPreferences({
    required SecureStorageService secureStorage,
    required SyncIdentityGuard ownershipGuard,
    required String syncEnabledKey,
    required String attachmentSyncEnabledKey,
  }) : _secureStorage = secureStorage,
       _ownershipGuard = ownershipGuard,
       _keySyncEnabled = syncEnabledKey,
       _keyAttachmentSyncEnabled = attachmentSyncEnabledKey;

  final SecureStorageService _secureStorage;
  final SyncIdentityGuard _ownershipGuard;
  final String _keySyncEnabled;
  final String _keyAttachmentSyncEnabled;

  /// Read exact stored consent, including absent or unrecognized values.
  /// Diagnostics and unlock resolution deliberately do not require ownership.
  Future<String?> readSyncEnabledRaw() => _secureStorage.read(_keySyncEnabled);

  /// Delete raw consent inside the caller's admitted departure step.
  Future<void> clearSyncEnabled() => _secureStorage.delete(_keySyncEnabled);

  /// Clear attachment consent after account deletion.
  Future<void> clearAttachmentSyncEnabled() =>
      _secureStorage.delete(_keyAttachmentSyncEnabled);

  /// Check if sync is enabled for this device
  Future<bool> isSyncEnabled() async {
    if (!_ownershipGuard.permitsSync) return false;
    final value = await _secureStorage.read(_keySyncEnabled);
    final enabled = value == 'true';
    AppLogger.instance.event(
      LogEvents.syncSyncSettingTrace,
      fields: {
        'setting': LogValue.token('sync_enabled'),
        'enabled': LogValue.flag(enabled),
      },
    );
    return enabled;
  }

  /// Set sync enabled state
  Future<void> setSyncEnabled(bool enabled) async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    await serializeSyncKeyMaterialMutation(_secureStorage, () async {
      _ownershipGuard.requireOwnedAuthenticatedPartition();
      await _secureStorage.write(_keySyncEnabled, enabled.toString());
    });
  }

  /// Publishes compensation when an activation write may have changed consent.
  Future<void> enableForResetActivation(
    void Function(Future<void> Function()) ownRollback,
  ) async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    await serializeSyncKeyMaterialMutation(_secureStorage, () async {
      _ownershipGuard.requireOwnedAuthenticatedPartition();
      final previous = await readSyncEnabledRaw();
      _ownershipGuard.requireOwnedAuthenticatedPartition();
      if (previous == 'true') return;
      Future<void> rollback() => _rollbackResetActivation(previous);
      try {
        await _secureStorage.write(_keySyncEnabled, 'true');
      } catch (_) {
        // A backend can commit before throwing. No other consent writer can
        // publish true during this FIFO turn.
        final observed = await readDeviceSyncConsent(
          readSyncEnabledRaw,
          'reset_activation_write_check',
          diagnosticScope: Object(),
        );
        if (!observed.readable || observed.value == 'true') {
          ownRollback(rollback);
        }
        rethrow;
      }
      ownRollback(rollback);
    });
  }

  Future<void> _rollbackResetActivation(String? previous) =>
      serializeSyncKeyMaterialMutation(_secureStorage, () async {
        (Object, StackTrace)? comparisonFailure;
        try {
          if (await readSyncEnabledRaw() != 'true') return;
        } catch (error, stackTrace) {
          comparisonFailure = (error, stackTrace);
        }
        // Restore the captured value if the comparison is unavailable. A
        // failed restoration propagates to the controller's rollback event.
        if (previous == null) {
          await clearSyncEnabled();
        } else {
          await _secureStorage.write(_keySyncEnabled, previous);
        }
        if (comparisonFailure case (final error, final stackTrace)) {
          Error.throwWithStackTrace(error, stackTrace);
        }
      });

  /// Get attachment sync enabled state (per-device setting)
  Future<bool> getAttachmentSyncEnabled() async {
    if (!_ownershipGuard.permitsSync) return false;
    final value = await _secureStorage.read(_keyAttachmentSyncEnabled);
    final enabled = value == 'true';
    AppLogger.instance.event(
      LogEvents.syncSyncSettingTrace,
      fields: {
        'setting': LogValue.token('attachment_sync'),
        'enabled': LogValue.flag(enabled),
      },
    );
    return enabled;
  }

  /// Set attachment sync enabled state (per-device setting)
  Future<void> setAttachmentSyncEnabled(bool enabled) async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    await _secureStorage.write(_keyAttachmentSyncEnabled, enabled.toString());
    AppLogger.instance.event(
      LogEvents.syncSyncSettingObserved,
      fields: {
        'setting': LogValue.token('attachment_sync'),
        'enabled': LogValue.flag(enabled),
      },
    );
  }
}
