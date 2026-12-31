// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/failure_diagnosis.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import 'settings_sync_controller.dart';
import '../../../../core/errors/exceptions.dart';

final settingsPrivacyControllerProvider =
    NotifierProvider<SettingsPrivacyController, bool>(
      SettingsPrivacyController.new,
    );

/// Account-owned work survives the settings route. Remote wipe evidence remains
/// in the auth store until encryption setup, so failed finalization is retryable.
class SettingsPrivacyController extends Notifier<bool> {
  int _revision = 0;

  @override
  bool build() {
    _revision++;
    ref.watch(localDataIdentityProvider);
    return false;
  }

  Future<SettingsWipeRemoteResult> wipeCloudData() async {
    if (state) {
      AppLogger.instance.event(
        LogEvents.syncRemoteWipeBlocked,
        fields: {
          'stage': LogValue.token('settings_finalization'),
          'reason': LogValue.token('operation_in_progress'),
        },
      );
      throw StateError('Privacy operation already running');
    }
    state = true;
    final settings = ref.read(settingsSyncControllerProvider);
    SyncAccountOperationAuthority? authority;
    final revision = _revision;
    final clock = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncRemoteWipeStarted,
      fields: {'stage': LogValue.token('settings_finalization')},
    );
    try {
      authority = settings.captureAccountOperationAuthority();
      authority.requireCurrent();
      final result = await settings.wipeAllRemoteData();
      authority.requireCurrent();
      if (!result.success) {
        // SyncAuthService owns remote deletion and cleanup diagnostics.
        return result;
      }
      await settings.clearAllSyncIds();
      authority.requireCurrent();
      await settings.signOutAllDevices(authority: authority);
      AppLogger.instance.event(
        LogEvents.syncRemoteWipeOk,
        fields: {
          'stage': LogValue.token('settings_finalization'),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
        },
      );
      return result;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        failureIsTimedOut(error)
            ? LogEvents.syncRemoteWipeTimedOut
            : LogEvents.syncCloudWipeFailed,
        fields: {
          'stage': LogValue.token('settings_finalization'),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncCloudReadFailed,
          ),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    } finally {
      await authority?.close();
      if (ref.mounted && revision == _revision) state = false;
    }
  }

  Future<SettingsAttachmentDeleteResult> setAttachmentSyncEnabled(
    bool enabled,
  ) async {
    if (state) {
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleBlocked,
        fields: {
          'stage': LogValue.token('settings_preference'),
          'reason': LogValue.token('operation_in_progress'),
        },
      );
      throw StateError('Privacy operation already running');
    }
    state = true;
    final settings = ref.read(settingsSyncControllerProvider);
    SyncAccountOperationAuthority? authority;
    final revision = _revision;
    final clock = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncAttachmentCycleStarted,
      fields: {'step': LogValue.token('settings_preference')},
    );
    void Function()? releaseUploads;
    try {
      authority = settings.captureAccountOperationAuthority();
      authority.requireCurrent();
      final result = enabled
          ? const SettingsAttachmentDeleteResult(success: true, deletedCount: 0)
          : await settings.deleteAllRemoteAttachments();
      releaseUploads = result.releaseUploads;
      authority.requireCurrent();
      if (!result.success) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentDeleteFailed,
          fields: {
            'stage': LogValue.token('remote_delete'),
            'errorCode': LogValue.errorCode(AppErrorCode.syncPreferenceFailed),
          },
        );
        return result;
      }
      await settings.setAttachmentSyncEnabled(enabled);
      AppLogger.instance.event(
        LogEvents.syncAttachmentSyncOk,
        fields: {
          'step': LogValue.token('settings_preference'),
          'enabled': LogValue.flag(enabled),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
        },
      );
      return result;
    } catch (error, stackTrace) {
      releaseUploads?.call();
      AppLogger.instance.event(
        failureIsTimedOut(error)
            ? LogEvents.syncCycleTimedOut
            : LogEvents.syncAttachmentDeleteFailed,
        fields: {
          'stage': LogValue.token('settings_preference'),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncPreferenceFailed,
          ),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    } finally {
      await authority?.close();
      if (ref.mounted && revision == _revision) state = false;
    }
  }
}
