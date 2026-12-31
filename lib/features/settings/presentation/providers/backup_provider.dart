// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/config/platform_ui.dart';
import '../../../../shared/providers/google_auth_capabilities_provider.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../data/providers/settings_backup_controller.dart';
import '../../../../services/backup/backup_models.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/subscription/premium_features.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../../../services/storage/secure_storage_provider.dart';
import '../../../../services/storage/secure_storage_service.dart';

enum _BackupEncryptionUpdateOperation {
  enableNewKey,
  disable,
  changePassword,
  enableStoredKey,
}

/// Provider for backup progress state
final backupProgressProvider =
    NotifierProvider<BackupProgressNotifier, BackupProgress?>(
      BackupProgressNotifier.new,
    );

/// Progress of the current foreground backup.
class BackupProgressNotifier extends Notifier<BackupProgress?> {
  @override
  BackupProgress? build() => null;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  BackupProgress? get state => super.state;

  @override
  set state(BackupProgress? value) => super.state = value;

  @override
  bool updateShouldNotify(BackupProgress? previous, BackupProgress? next) =>
      !identical(previous, next);
}

/// Binds existing UI state operations for the data-layer foreground adapter.
final foregroundBackupHooksProvider = Provider<BackupJobPresentationHooks>(
  (ref) => BackupJobPresentationHooks(
    disableSchedule: () =>
        ref.read(scheduledBackupSettingsProvider.notifier).setEnabled(false),
    readSettings: () => ref.read(effectiveBackupSettingsProvider),
    readEncryption: () {
      final notifier = ref.read(backupEncryptionStateProvider.notifier);
      return BackupJobEncryption(
        waitForResolution: notifier.waitForResolution,
        readState: () {
          final state = ref.read(backupEncryptionStateProvider);
          return (
            isEncryptionEnabled: state.isEncryptionEnabled,
            hasEncryptionKey: state.hasEncryptionKey,
            isLoading: state.isLoading,
          );
        },
        getEncryptionKey: notifier.getEncryptionKey,
      );
    },
    publishSuccess: updateLastBackupInfo,
    publishFailure: updateLastBackupFailureInfo,
    invalidateComprehensive: () =>
        ref.invalidate(comprehensiveBackupInfoProvider),
    invalidateLocal: () => ref.invalidate(localBackupsProvider),
    invalidateCloud: (provider) =>
        ref.invalidate(cloudBackupsProvider(provider)),
  ),
);

/// Provider for Google Drive connection state
final googleDriveStateProvider =
    NotifierProvider<GoogleDriveStateNotifier, GoogleDriveState>(
      GoogleDriveStateNotifier.new,
    );

final s3BackupSnapshotProvider =
    FutureProvider<SettingsRemoteBackupSnapshot<S3BackupConfig>>((ref) async {
      try {
        ref.watch(localDataIdentityProvider);
        return await ref.read(settingsBackupControllerProvider).getS3Snapshot();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.backupS3SnapshotLoadFailed,
          error: error,
          stackTrace: stackTrace,
        );
        rethrow;
      }
    });

final networkShareBackupSnapshotProvider =
    FutureProvider<SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>>((
      ref,
    ) async {
      try {
        ref.watch(localDataIdentityProvider);
        return await ref
            .read(settingsBackupControllerProvider)
            .getNetworkShareSnapshot();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.backupNetworkShareSnapshotLoadFailed,
          error: error,
          stackTrace: stackTrace,
        );
        rethrow;
      }
    });

/// State for Google Drive connection
class GoogleDriveState {
  final bool isConnected;
  final bool isLive;
  final bool isLoading;
  final CloudUserInfo? userInfo;
  final StorageQuota? quota;
  final BackupErrorType? error;
  final bool remoteRevocationUnknown;

  const GoogleDriveState({
    this.isConnected = false,
    this.isLive = false,
    this.isLoading = false,
    this.userInfo,
    this.quota,
    this.error,
    this.remoteRevocationUnknown = false,
  });

  GoogleDriveState copyWith({
    bool? isConnected,
    bool? isLive,
    bool? isLoading,
    CloudUserInfo? userInfo,
    StorageQuota? quota,
    BackupErrorType? error,
    bool? remoteRevocationUnknown,
  }) => GoogleDriveState(
    isConnected: isConnected ?? this.isConnected,
    isLive: isLive ?? this.isLive,
    isLoading: isLoading ?? this.isLoading,
    userInfo: userInfo ?? this.userInfo,
    quota: quota ?? this.quota,
    error: error,
    remoteRevocationUnknown:
        remoteRevocationUnknown ?? this.remoteRevocationUnknown,
  );
}

/// Notifier for Google Drive state
class GoogleDriveStateNotifier extends Notifier<GoogleDriveState> {
  static int _instanceCounter = 0;
  late int _instanceId;
  late LocalDataIdentity _identity;
  Object? _buildToken;

  @override
  GoogleDriveState build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    _identity = identity;
    _buildToken = token;
    _instanceId = ++_instanceCounter;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    AppLogger.instance.event(
      LogEvents.backupProviderInitializeOk,
      fields: {
        'provider': LogValue.name(CloudProviderType.googleDrive),
        'instance': LogValue.number(_instanceId),
      },
    );
    Future.microtask(() => _checkConnection(identity, token));
    return const GoogleDriveState();
  }

  SettingsBackupController get _controller =>
      ref.read(settingsBackupControllerProvider);

  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _identity == identity && identical(_buildToken, token);

  Future<void> _checkConnection(
    LocalDataIdentity identity,
    Object token,
  ) async {
    // Skip on desktop platforms - Google Sign-In not supported
    if (PlatformUI.isDesktop) {
      if (_isCurrent(identity, token)) {
        state = const GoogleDriveState(isConnected: false);
      }
      return;
    }

    AppLogger.instance.event(
      LogEvents.backupProviderAuthStateObserved,
      fields: {
        'provider': LogValue.name(CloudProviderType.googleDrive),
        'phase': LogValue.token('check_started'),
        'instance': LogValue.number(_instanceId),
      },
    );
    state = state.copyWith(isLoading: true);
    try {
      AppLogger.instance.event(
        LogEvents.backupProviderAuthStateObserved,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('query_started'),
          'instance': LogValue.number(_instanceId),
        },
      );
      final snapshot = await _controller.getGoogleDriveSnapshot();
      if (!_isCurrent(identity, token)) return;
      AppLogger.instance.event(
        LogEvents.backupProviderAuthStateObserved,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('query_completed'),
          'instance': LogValue.number(_instanceId),
          'connected': LogValue.flag(snapshot.isConnected),
        },
      );
      if (snapshot.isConnected) {
        state = GoogleDriveState(
          isConnected: true,
          isLive: snapshot.isLive,
          userInfo: snapshot.userInfo,
          quota: snapshot.quota,
        );
      } else {
        state = const GoogleDriveState(isConnected: false);
      }
    } catch (e, st) {
      if (!_isCurrent(identity, token)) return;
      if (e is BackupException &&
          (e.type == BackupErrorType.cloudAuthOutcomeUnknown ||
              e.type == BackupErrorType.storageQuotaOutcomeUnknown)) {
        AppLogger.instance.event(
          e.type == BackupErrorType.cloudAuthOutcomeUnknown
              ? LogEvents.backupProviderSignInOutcomeUnknownDegraded
              : LogEvents.backupProviderQuotaOutcomeUnknownDegraded,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'errorCode': LogValue.errorCode(e.errorCode),
          },
        );
        state = state.copyWith(
          isLoading: false,
          isLive: e.type == BackupErrorType.cloudAuthOutcomeUnknown
              ? false
              : state.isLive,
          error: e.type,
        );
      } else {
        AppLogger.instance.event(
          LogEvents.backupProviderAuthFailed,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'instance': LogValue.number(_instanceId),
            'errorCode': LogValue.errorCode(
              (e is BackupException ? e.type : BackupErrorType.unknown)
                  .errorCode,
            ),
          },
          error: e,
          stackTrace: st,
          localErrorDetail: true,
        );
        state = GoogleDriveState(
          isConnected: false,
          error: e is BackupException ? e.type : BackupErrorType.unknown,
        );
      }
    }
    if (_isCurrent(identity, token)) {
      AppLogger.instance.event(
        LogEvents.backupProviderAuthStateObserved,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('check_finished'),
          'instance': LogValue.number(_instanceId),
        },
      );
    }
  }

  Future<bool> signIn() async {
    final identity = _identity;
    final token = _buildToken!;
    AppLogger.instance.event(
      LogEvents.backupProviderSignInStarted,
      fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
    );
    state = state.copyWith(
      isLoading: true,
      error: null,
      remoteRevocationUnknown: false,
    );
    try {
      final result = await _controller.signInToGoogleDrive();
      if (!_isCurrent(identity, token)) return false;
      AppLogger.instance.event(
        LogEvents.backupProviderSignInProgress,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'success': LogValue.flag(result.success),
          'cancelled': LogValue.flag(result.cancelled),
        },
      );
      if (result.success) {
        final snapshot = await _controller.getGoogleDriveSnapshot();
        if (!_isCurrent(identity, token)) return false;
        state = GoogleDriveState(
          isConnected: true,
          isLive: snapshot.isLive,
          userInfo: snapshot.userInfo,
          quota: snapshot.quota,
        );
        return true;
      } else if (result.cancelled) {
        state = const GoogleDriveState(isConnected: false);
        return false;
      } else {
        final errorType = result.errorType ?? BackupErrorType.cloudAuthFailed;
        state =
            errorType == BackupErrorType.cloudAuthOutcomeUnknown ||
                errorType == BackupErrorType.storageQuotaOutcomeUnknown
            ? state.copyWith(
                isLoading: false,
                isLive: errorType == BackupErrorType.cloudAuthOutcomeUnknown
                    ? false
                    : state.isLive,
                error: errorType,
              )
            : GoogleDriveState(isConnected: false, error: errorType);
        return false;
      }
    } catch (e, st) {
      if (!_isCurrent(identity, token)) return false;
      if (e is BackupException &&
          (e.type == BackupErrorType.cloudAuthOutcomeUnknown ||
              e.type == BackupErrorType.storageQuotaOutcomeUnknown)) {
        AppLogger.instance.event(
          e.type == BackupErrorType.cloudAuthOutcomeUnknown
              ? LogEvents.backupProviderSignInOutcomeUnknownDegraded
              : LogEvents.backupProviderQuotaOutcomeUnknownDegraded,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'errorCode': LogValue.errorCode(e.errorCode),
          },
        );
        state = state.copyWith(
          isLoading: false,
          isLive: e.type == BackupErrorType.cloudAuthOutcomeUnknown
              ? false
              : state.isLive,
          error: e.type,
        );
      } else {
        AppLogger.instance.event(
          LogEvents.backupProviderSignInFailed,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'errorCode': LogValue.errorCode(
              (e is BackupException ? e.type : BackupErrorType.unknown)
                  .errorCode,
            ),
          },
          error: e,
          stackTrace: st,
          localErrorDetail: true,
        );
        state = GoogleDriveState(
          isConnected: false,
          error: e is BackupException ? e.type : BackupErrorType.unknown,
        );
      }
      return false;
    }
  }

  Future<void> signOut() async {
    final identity = _identity;
    final token = _buildToken!;
    AppLogger.instance.event(
      LogEvents.backupProviderApiStarted,
      fields: {
        'provider': LogValue.name(CloudProviderType.googleDrive),
        'operation': LogValue.token('sign_out'),
      },
    );
    state = state.copyWith(isLoading: true);
    try {
      await _controller.signOutFromGoogleDrive();
      if (_isCurrent(identity, token)) {
        state = const GoogleDriveState(isConnected: false);
      }
    } catch (e, st) {
      final revocationUnknown =
          e is BackupException &&
          e.type == BackupErrorType.cloudAuthOutcomeUnknown;
      AppLogger.instance.event(
        revocationUnknown
            ? LogEvents.backupProviderSignOutOutcomeUnknownDegraded
            : LogEvents.backupRemoteDisconnectFailed,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'errorCode': LogValue.errorCode(
            (e is BackupException ? e.type : BackupErrorType.unknown).errorCode,
          ),
        },
        error: revocationUnknown ? null : e,
        stackTrace: revocationUnknown ? null : st,
        localErrorDetail: !revocationUnknown,
      );
      if (_isCurrent(identity, token)) {
        state = revocationUnknown
            ? const GoogleDriveState(
                error: BackupErrorType.cloudAuthOutcomeUnknown,
                remoteRevocationUnknown: true,
              )
            : state.copyWith(
                isLoading: false,
                error: e is BackupException ? e.type : BackupErrorType.unknown,
              );
      }
    }
  }

  Future<void> refresh() {
    return _checkConnection(_identity, _buildToken!);
  }
}

/// Provider for cloud backups list
/// Counter for tracking provider invocations
int _cloudBackupsCounter = 0;

final cloudBackupsProvider =
    FutureProvider.family<List<CloudBackupInfo>, CloudProviderType>((
      ref,
      providerType,
    ) async {
      ref.watch(localDataIdentityProvider);
      final invocationId = ++_cloudBackupsCounter;
      AppLogger.instance.event(
        LogEvents.backupProviderApiStarted,
        fields: {
          'provider': LogValue.name(providerType),
          'operation': LogValue.token('list_backups'),
          'invocation': LogValue.number(invocationId),
        },
      );
      final controller = ref.read(settingsBackupControllerProvider);

      switch (providerType) {
        case CloudProviderType.googleDrive:
          // Skip on desktop platforms - Google Sign-In not supported
          if (PlatformUI.isDesktop) {
            AppLogger.instance.event(
              LogEvents.backupProviderApiObserved,
              fields: {
                'provider': LogValue.name(providerType),
                'operation': LogValue.token('list_backups'),
                'state': LogValue.token('desktop_skipped'),
                'invocation': LogValue.number(invocationId),
              },
            );
            return [];
          }
          AppLogger.instance.event(
            LogEvents.backupProviderAuthStateObserved,
            fields: {
              'provider': LogValue.name(providerType),
              'phase': LogValue.token('list_preflight'),
              'invocation': LogValue.number(invocationId),
            },
          );
          final isConnected = await controller.isGoogleDriveConnected();
          AppLogger.instance.event(
            LogEvents.backupProviderAuthStateObserved,
            fields: {
              'provider': LogValue.name(providerType),
              'phase': LogValue.token('list_preflight_completed'),
              'connected': LogValue.flag(isConnected),
              'invocation': LogValue.number(invocationId),
            },
          );
          if (!isConnected) return [];
          AppLogger.instance.event(
            LogEvents.backupProviderApiStarted,
            fields: {
              'provider': LogValue.name(providerType),
              'operation': LogValue.token('fetch_backup_list'),
              'invocation': LogValue.number(invocationId),
            },
          );
          final backups = await controller.listCloudBackups(providerType);
          AppLogger.instance.event(
            LogEvents.backupProviderApiOk,
            fields: {
              'provider': LogValue.name(providerType),
              'operation': LogValue.token('list_backups'),
              'backupCount': LogValue.count(backups.length),
              'invocation': LogValue.number(invocationId),
            },
          );
          return backups;
        case CloudProviderType.s3:
        case CloudProviderType.networkShare:
          final backups = await controller.listCloudBackups(providerType);
          AppLogger.instance.event(
            LogEvents.backupProviderApiOk,
            fields: {
              'provider': LogValue.name(providerType),
              'operation': LogValue.token('list_backups'),
              'backupCount': LogValue.count(backups.length),
              'invocation': LogValue.number(invocationId),
            },
          );
          return backups;
        default:
          return [];
      }
    });

/// Provider for local backups list
final localBackupsProvider = FutureProvider<List<LocalBackupInfo>>((ref) async {
  ref.watch(localDataIdentityProvider);
  final cancellation = BackupCancellationToken();
  ref.onDispose(cancellation.cancel);
  return ref
      .read(settingsBackupControllerProvider)
      .listLocalBackups(cancellationToken: cancellation);
});

/// Provider for estimated backup size
final estimatedBackupSizeProvider = FutureProvider<BackupStatistics>((
  ref,
) async {
  ref.watch(localDataIdentityProvider);
  return ref.read(settingsBackupControllerProvider).estimateBackupSize();
});

/// Provider for scheduled backup settings
final scheduledBackupSettingsProvider =
    NotifierProvider<ScheduledBackupSettingsNotifier, ScheduledBackupSettings>(
      ScheduledBackupSettingsNotifier.new,
    );

/// Notifier for scheduled backup settings
class ScheduledBackupSettingsNotifier
    extends Notifier<ScheduledBackupSettings> {
  static const _prefsKey = 'scheduled_backup_settings';
  late LocalDataIdentity _identity;
  Object? _buildToken;
  Completer<void>? _loadCompleter;
  bool _isResolved = false;

  @override
  ScheduledBackupSettings build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    final loadCompleter = Completer<void>();
    _identity = identity;
    _buildToken = token;
    _loadCompleter = loadCompleter;
    _isResolved = false;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _load(identity, token, loadCompleter);
    return const ScheduledBackupSettings();
  }

  bool get isResolved => _isResolved;

  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _identity == identity && identical(_buildToken, token);

  Future<void> waitForResolution() async {
    if (_isResolved) return;
    await _loadCompleter?.future;
  }

  Future<void> _load(
    LocalDataIdentity identity,
    Object token,
    Completer<void> loadCompleter,
  ) async {
    try {
      final prefs = await ref.read(
        localDataSharedPreferencesProvider(identity),
      );
      final json = prefs.getString(localDataPreferenceKey(identity, _prefsKey));
      if (!_isCurrent(identity, token)) return;
      var loaded = const ScheduledBackupSettings();
      if (json != null) {
        try {
          final map = jsonDecode(json) as Map<String, dynamic>;
          loaded = ScheduledBackupSettings.fromJson(map);
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.settingsScheduledBackupSettingsDegraded,
            fields: {'state': LogValue.token('malformed')},
            error: error,
            stackTrace: stackTrace,
          );
          // Malformed prefs JSON (e.g. older schema) — fall back to defaults.
        }
      }
      if (!_isCurrent(identity, token)) return;
      state = loaded;
      _isResolved = true;
      ref.invalidate(isScheduledBackupSettingsResolvedProvider);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.settingsScheduledBackupSettingsDegraded,
        fields: {'state': LogValue.token('unresolved')},
        error: error,
      );
    } finally {
      if (!loadCompleter.isCompleted) loadCompleter.complete();
    }
  }

  Future<bool> _waitForCurrent(LocalDataIdentity identity, Object token) async {
    await waitForResolution();
    return _isCurrent(identity, token) && _isResolved;
  }

  Future<void> _saveFor(
    LocalDataIdentity identity,
    Object token,
    ScheduledBackupSettings settings,
  ) async {
    // Once Drive is selected while connected it becomes a required destination.
    if (settings.implicitGoogleDrive &&
        ref.read(nativeGoogleAuthAvailableProvider) &&
        ref.read(googleDriveStateProvider).isConnected) {
      settings = settings.copyWith(implicitGoogleDrive: false);
      if (_isCurrent(identity, token)) state = settings;
    }
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    await prefs.setString(
      localDataPreferenceKey(identity, _prefsKey),
      jsonEncode(settings.toJson()),
    );

    // Never reconfigure the next account's scheduler from a stale save.
    if (!_isCurrent(identity, token)) return;
    await ref
        .read(settingsBackupControllerProvider)
        .saveScheduledBackupSettings(settings);
  }

  Future<void> setEnabled(bool enabled) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    if (enabled &&
        !ref.read(featureUnlockedProvider(PremiumFeature.localBackup))) {
      AppLogger.instance.event(
        LogEvents.settingsScheduledBackupSettingsObserved,
        fields: {
          'action': LogValue.token('enable'),
          'allowed': LogValue.flag(false),
        },
      );
      enabled = false;
    }
    state = state.copyWith(enabled: enabled);
    await _saveFor(identity, token, state);
  }

  Future<void> setFrequency(BackupFrequency frequency) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    state = state.copyWith(frequency: frequency);
    await _saveFor(identity, token, state);
  }

  Future<void> setPreferredTime(int hour, int minute) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    state = state.copyWith(preferredHour: hour, preferredMinute: minute);
    await _saveFor(identity, token, state);
  }

  Future<void> setCloudProvider(CloudProviderType? provider) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    state = state.copyWith(cloudProvider: provider);
    await _saveFor(identity, token, state);
  }

  Future<void> setWifiOnly(bool wifiOnly) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    state = state.copyWith(wifiOnly: wifiOnly);
    await _saveFor(identity, token, state);
  }

  Future<void> setRequiresCharging(bool requiresCharging) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    state = state.copyWith(requiresCharging: requiresCharging);
    await _saveFor(identity, token, state);
  }

  Future<void> setKeepBackupCount(int count) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    state = state.copyWith(keepBackupCount: count);
    await _saveFor(identity, token, state);
  }

  Future<void> setTargets(Set<BackupTarget> targets) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    state = state.copyWith(targets: targets, implicitGoogleDrive: false);
    await _saveFor(identity, token, state);
  }

  Future<void> toggleTarget(BackupTarget target, bool enabled) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    final newTargets = Set<BackupTarget>.from(state.targets);
    if (enabled) {
      newTargets.add(target);
    } else {
      newTargets.remove(target);
    }
    // Ensure at least one target is always selected
    if (newTargets.isNotEmpty) {
      state = state.copyWith(
        targets: newTargets,
        implicitGoogleDrive: target == BackupTarget.googleDrive
            ? false
            : state.implicitGoogleDrive,
      );
      await _saveFor(identity, token, state);
    }
  }

  Future<void> removeTargetWithLocalFallback(BackupTarget target) async {
    final identity = _identity;
    final token = _buildToken!;
    if (!await _waitForCurrent(identity, token)) return;
    final newTargets = Set<BackupTarget>.from(state.targets)..remove(target);
    if (newTargets.isEmpty) {
      newTargets.add(BackupTarget.local);
    }
    state = state.copyWith(
      targets: newTargets,
      implicitGoogleDrive: target == BackupTarget.googleDrive
          ? false
          : state.implicitGoogleDrive,
    );
    await _saveFor(identity, token, state);
  }
}

final isScheduledBackupSettingsResolvedProvider = Provider<bool>((ref) {
  ref.watch(scheduledBackupSettingsProvider);
  return ref.read(scheduledBackupSettingsProvider.notifier).isResolved;
});

/// Provider for last backup info (simple DateTime for backward compatibility)
final lastBackupInfoProvider = FutureProvider<DateTime?>((ref) async {
  final identity = ref.watch(localDataIdentityProvider);
  final prefs = await SharedPreferences.getInstance();
  final timestamp = prefs.getString(
    localDataPreferenceKey(identity, 'last_backup_timestamp'),
  );
  if (timestamp != null) {
    return DateTime.tryParse(timestamp);
  }
  return null;
});

/// Provider for comprehensive last backup info
/// This provider combines stored backup info with actual backup files to ensure
/// it always shows accurate data (even after restore when stored info might be stale)
int _comprehensiveBackupCounter = 0;

final comprehensiveBackupInfoProvider = FutureProvider<LastBackupInfo>((
  ref,
) async {
  final identity = ref.watch(localDataIdentityProvider);
  final invocationId = ++_comprehensiveBackupCounter;
  AppLogger.instance.event(
    LogEvents.backupProviderApiStarted,
    fields: {
      'operation': LogValue.token('last_backup_scan'),
      'invocation': LogValue.number(invocationId),
    },
  );

  // First, try to get stored info from SharedPreferences
  final prefs = await SharedPreferences.getInstance();
  LastBackupInfo? storedInfo;

  final json = prefs.getString(
    localDataPreferenceKey(identity, 'last_backup_info'),
  );
  if (json != null) {
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      storedInfo = LastBackupInfo.fromJson(map);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupLastBackupInfoLoadDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      // Fall back to simple timestamp if new format fails
      final timestamp = prefs.getString(
        localDataPreferenceKey(identity, 'last_backup_timestamp'),
      );
      if (timestamp != null) {
        storedInfo = LastBackupInfo(
          lastBackupTime: DateTime.tryParse(timestamp),
        );
      }
    }
  }

  // Now also check actual backups on disk/cloud
  DateTime? newestBackupTime;
  int? newestBackupSize;
  String? newestBackupName;
  Set<BackupTarget> newestTargets = {};

  try {
    // Check local backups
    final localBackups = await ref.read(localBackupsProvider.future);
    if (localBackups.isNotEmpty) {
      final newest = localBackups.reduce(
        (a, b) => a.createdAt.isAfter(b.createdAt) ? a : b,
      );
      newestBackupTime = newest.createdAt;
      newestBackupSize = newest.fileSize;
      newestBackupName = newest.fileName;
      newestTargets.add(BackupTarget.local);
    }
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.backupLastBackupLocalScanDegraded,
      error: error,
      stackTrace: stackTrace,
    );
  }

  try {
    // Check Google Drive backups (skip on desktop - Google Sign-In not supported)
    if (!PlatformUI.isDesktop) {
      AppLogger.instance.event(
        LogEvents.backupProviderAuthStateObserved,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('last_backup_scan_preflight'),
          'invocation': LogValue.number(invocationId),
        },
      );
      final controller = ref.read(settingsBackupControllerProvider);
      if (await controller.isGoogleDriveConnected()) {
        AppLogger.instance.event(
          LogEvents.backupProviderApiStarted,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'operation': LogValue.token('last_backup_cloud_scan'),
            'invocation': LogValue.number(invocationId),
          },
        );
        final cloudBackups = await ref.read(
          cloudBackupsProvider(CloudProviderType.googleDrive).future,
        );
        AppLogger.instance.event(
          LogEvents.backupProviderApiOk,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'operation': LogValue.token('last_backup_cloud_scan'),
            'backupCount': LogValue.count(cloudBackups.length),
            'invocation': LogValue.number(invocationId),
          },
        );
        if (cloudBackups.isNotEmpty) {
          final newest = cloudBackups.reduce(
            (a, b) => a.createdAt.isAfter(b.createdAt) ? a : b,
          );
          // If cloud backup is newer than local, use it
          if (newestBackupTime == null ||
              newest.createdAt.isAfter(newestBackupTime)) {
            newestBackupTime = newest.createdAt;
            newestBackupSize = newest.fileSize;
            newestBackupName = newest.fileName;
            newestTargets = {BackupTarget.googleDrive};
          } else if (newest.createdAt == newestBackupTime) {
            // Same time - backup is in both places
            newestTargets.add(BackupTarget.googleDrive);
          }
        }
      } else {
        AppLogger.instance.event(
          LogEvents.backupProviderAuthStateObserved,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'phase': LogValue.token('last_backup_scan_skipped'),
            'connected': LogValue.flag(false),
            'invocation': LogValue.number(invocationId),
          },
        );
      }
    }
  } catch (e) {
    // Ignore errors checking Google Drive backups
    AppLogger.instance.event(
      LogEvents.backupProviderApiObserved,
      fields: {
        'provider': LogValue.name(CloudProviderType.googleDrive),
        'operation': LogValue.token('last_backup_cloud_scan'),
        'state': LogValue.token('check_skipped'),
        'invocation': LogValue.number(invocationId),
      },
      error: e,
    );
  }

  for (final remoteType in [
    CloudProviderType.s3,
    CloudProviderType.networkShare,
  ]) {
    try {
      final remoteBackups = await ref.read(
        cloudBackupsProvider(remoteType).future,
      );
      if (remoteBackups.isEmpty) continue;
      final newest = remoteBackups.reduce(
        (a, b) => a.createdAt.isAfter(b.createdAt) ? a : b,
      );
      final target = remoteType == CloudProviderType.s3
          ? BackupTarget.s3
          : BackupTarget.networkShare;
      if (newestBackupTime == null ||
          newest.createdAt.isAfter(newestBackupTime)) {
        newestBackupTime = newest.createdAt;
        newestBackupSize = newest.fileSize;
        newestBackupName = newest.fileName;
        newestTargets = {target};
      } else if (newest.createdAt == newestBackupTime) {
        newestTargets.add(target);
      }
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderApiObserved,
        fields: {
          'provider': LogValue.name(remoteType),
          'operation': LogValue.token('last_backup_remote_scan'),
          'state': LogValue.token('check_skipped'),
          'invocation': LogValue.number(invocationId),
        },
        error: e,
      );
    }
  }

  // If we found actual backups, use that info (it's more reliable)
  if (newestBackupTime != null) {
    // If stored info is more recent, prefer it (user just created a backup)
    if (storedInfo?.lastBackupTime != null &&
        storedInfo!.lastBackupTime!.isAfter(newestBackupTime)) {
      return storedInfo;
    }
    return LastBackupInfo(
      lastBackupTime: newestBackupTime,
      lastBackupSizeBytes: newestBackupSize,
      lastBackupFileName: newestBackupName,
      wasSuccessful: true,
      lastTargets: newestTargets,
    );
  }

  // No actual backups found, return stored info or empty
  return storedInfo ?? const LastBackupInfo();
});

/// Update last backup timestamp (simple version for backward compatibility)
Future<void> updateLastBackupTimestamp(LocalDataIdentity identity) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(
    localDataPreferenceKey(identity, 'last_backup_timestamp'),
    DateTime.now().toIso8601String(),
  );
}

/// Update comprehensive backup info
///
/// This writes to two SharedPreferences keys:
/// - 'last_backup_info': Full LastBackupInfo as JSON (for UI display)
/// - 'last_backup_timestamp': ISO8601 timestamp string (single source of truth
///   shared with BackupScheduler.getLastAutoBackupTime() for scheduling logic)
Future<void> updateLastBackupInfo(
  LocalDataIdentity identity,
  LastBackupInfo info,
) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(
    localDataPreferenceKey(identity, 'last_backup_info'),
    jsonEncode(info.toJson()),
  );
  // This timestamp is the single source of truth for backup scheduling
  // BackupScheduler reads from this same key to determine if backup is due
  if (info.lastBackupTime != null) {
    await prefs.setString(
      localDataPreferenceKey(identity, 'last_backup_timestamp'),
      info.lastBackupTime!.toIso8601String(),
    );
  }
}

/// Records a completed-failure status without moving the last success time.
///
/// Unknown upload outcomes remain pending reconciliation and do not publish a
/// failure status because the destination may already contain the backup.
Future<bool> updateLastBackupFailureInfo(
  LocalDataIdentity identity,
  BackupResult result,
) async {
  if (result.hasUnknownUploadOutcome) return false;
  final prefs = await SharedPreferences.getInstance();
  final info = LastBackupInfo(
    lastBackupTime: DateTime.now(),
    wasSuccessful: false,
    // Persist only the stable code; raw failure text never reaches the UI.
    lastErrorCode: (result.errorType ?? BackupErrorType.unknown).errorCode,
  );
  await prefs.setString(
    localDataPreferenceKey(identity, 'last_backup_info'),
    jsonEncode(info.toJson()),
  );
  return true;
}

/// The same target policy supplies display, admission and foreground scheduling.
final effectiveBackupSettingsProvider = Provider<ScheduledBackupSettings>((
  ref,
) {
  final settings = ref.watch(scheduledBackupSettingsProvider);
  final nativeGoogle = ref.watch(nativeGoogleAuthAvailableProvider);
  final drive = nativeGoogle ? ref.watch(googleDriveStateProvider) : null;
  final effective = settings.effectiveFor({
    BackupTarget.local,
    if (drive?.isConnected == true) BackupTarget.googleDrive,
  });
  AppLogger.instance.event(
    LogEvents.settingsScheduledBackupSettingsObserved,
    fields: {
      'action': LogValue.token('effective_targets'),
      'targetCount': LogValue.count(effective.targets.length),
      'implicitGoogleDrive': LogValue.flag(settings.implicitGoogleDrive),
      'connected': LogValue.flag(drive?.isConnected == true),
    },
  );
  return effective;
});

/// State for backup encryption settings
class BackupEncryptionState {
  final bool isLoading;
  final bool isEncryptionEnabled;
  final bool hasEncryptionKey;
  final bool isResolved;
  final BackupErrorType? error;

  const BackupEncryptionState({
    this.isLoading = false,
    this.isEncryptionEnabled = false,
    this.hasEncryptionKey = false,
    this.isResolved = false,
    this.error,
  });

  bool get canScheduleBackups =>
      isResolved && !isLoading && isEncryptionEnabled && hasEncryptionKey;

  BackupEncryptionState copyWith({
    bool? isLoading,
    bool? isEncryptionEnabled,
    bool? hasEncryptionKey,
    bool? isResolved,
    BackupErrorType? error,
  }) => BackupEncryptionState(
    isLoading: isLoading ?? this.isLoading,
    isEncryptionEnabled: isEncryptionEnabled ?? this.isEncryptionEnabled,
    hasEncryptionKey: hasEncryptionKey ?? this.hasEncryptionKey,
    isResolved: isResolved ?? this.isResolved,
    error: error,
  );
}

enum BackupEncryptionUpdateOutcome { succeeded, failed, abandoned }

/// Provider for backup encryption state
final backupEncryptionStateProvider =
    NotifierProvider<BackupEncryptionStateNotifier, BackupEncryptionState>(
      BackupEncryptionStateNotifier.new,
    );

final isBackupEncryptionResolvedProvider = Provider<bool>((ref) {
  return ref.watch(
    backupEncryptionStateProvider.select((state) => state.isResolved),
  );
});

/// Notifier for backup encryption state
class BackupEncryptionStateNotifier extends Notifier<BackupEncryptionState> {
  static const _enabledKey = 'backup_encryption_enabled';
  late SecureStorageService _storage;
  Object? _buildToken;
  Completer<void>? _resolutionCompleter;
  Object? _resolutionError;

  String _enabledPreferenceKey(SecureStorageService storage) =>
      localDataPreferenceKey(storage.localDataIdentity, _enabledKey);

  @override
  BackupEncryptionState build() {
    final storage = ref.watch(secureStorageProvider);
    final token = Object();
    final resolutionCompleter = Completer<void>();
    _storage = storage;
    _buildToken = token;
    _resolutionCompleter = resolutionCompleter;
    _resolutionError = null;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _load(storage, token, resolutionCompleter);
    return const BackupEncryptionState(isLoading: true);
  }

  bool _isCurrent(SecureStorageService storage, Object token) =>
      identical(_storage, storage) && identical(_buildToken, token);

  BackupEncryptionUpdateOutcome _abandonUpdate(
    _BackupEncryptionUpdateOperation operation, {
    required bool writeCompleted,
  }) {
    AppLogger.instance.event(
      LogEvents.backupEncryptionUpdateAbandoned,
      fields: {
        'operation': LogValue.name(operation),
        'writeCompleted': LogValue.flag(writeCompleted),
      },
    );
    return BackupEncryptionUpdateOutcome.abandoned;
  }

  Future<void> _load(
    SecureStorageService storage,
    Object token,
    Completer<void> resolutionCompleter,
  ) async {
    AppLogger.instance.event(
      LogEvents.backupProviderApiStarted,
      fields: {'operation': LogValue.token('load_encryption')},
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      final hasKey = await storage.hasBackupEncryptionKey();
      if (hasKey) {
        await storage.ensureBackupEncryptionVerifier();
        await storage.ensureBackupV2KeyMaterial();
      }
      final saved = prefs.getBool(_enabledPreferenceKey(storage));
      if (!_isCurrent(storage, token)) return;

      state = BackupEncryptionState(
        // A lost choice or key must take the missing-key path.
        isEncryptionEnabled: saved ?? prefs.settingsLost,
        hasEncryptionKey: hasKey,
        isResolved: true,
      );
      AppLogger.instance.event(
        LogEvents.backupProviderApiOk,
        fields: {
          'operation': LogValue.token('load_encryption'),
          'enabled': LogValue.flag(state.isEncryptionEnabled),
          'hasKey': LogValue.flag(hasKey),
        },
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupEncryptionResolutionFailed,
        fields: asyncReadFailureFields(e),
        error: e,
        stackTrace: stackTrace,
      );
      if (_isCurrent(storage, token)) {
        _resolutionError = e;
        state = const BackupEncryptionState(
          error: BackupErrorType.encryptionFailed,
        );
      }
    } finally {
      if (!resolutionCompleter.isCompleted) {
        resolutionCompleter.complete();
      }
    }
  }

  Future<void> waitForResolution() async {
    if (state.isResolved) return;
    await _resolutionCompleter?.future;
    if (state.isResolved) return;
    final error = _resolutionError;
    if (error is SecureStorageException) throw error;
    throw BackupEncryptionConfigurationReadException(cause: error);
  }

  /// Enable encryption and set the key
  Future<BackupEncryptionUpdateOutcome> enableEncryption(
    String password,
  ) async {
    final storage = _storage;
    final token = _buildToken!;
    state = state.copyWith(isLoading: true, error: null);
    try {
      await storage.saveBackupEncryptionKey(password);
      if (!_isCurrent(storage, token)) {
        return _abandonUpdate(
          _BackupEncryptionUpdateOperation.enableNewKey,
          writeCompleted: true,
        );
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_enabledPreferenceKey(storage), true);
      if (!_isCurrent(storage, token)) {
        return _abandonUpdate(
          _BackupEncryptionUpdateOperation.enableNewKey,
          writeCompleted: true,
        );
      }

      state = const BackupEncryptionState(
        isEncryptionEnabled: true,
        hasEncryptionKey: true,
        isResolved: true,
      );
      return BackupEncryptionUpdateOutcome.succeeded;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.backupEncryptionUpdateFailed,
        fields: {
          'operation': LogValue.name(
            _BackupEncryptionUpdateOperation.enableNewKey,
          ),
          'errorCode': LogValue.errorCode(
            BackupErrorType.encryptionFailed.errorCode,
          ),
          'errorType': LogValue.errorType(e),
        },
        error: e,
        stackTrace: st,
        localErrorDetail: true,
      );
      if (_isCurrent(storage, token)) {
        state = state.copyWith(
          isLoading: false,
          error: BackupErrorType.encryptionFailed,
        );
      }
      return BackupEncryptionUpdateOutcome.failed;
    }
  }

  /// Disable encryption (keeps the key for future use)
  Future<BackupEncryptionUpdateOutcome> disableEncryption() async {
    final storage = _storage;
    final token = _buildToken!;
    state = state.copyWith(isLoading: true, error: null);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_enabledPreferenceKey(storage), false);
      if (!_isCurrent(storage, token)) {
        return _abandonUpdate(
          _BackupEncryptionUpdateOperation.disable,
          writeCompleted: true,
        );
      }

      state = state.copyWith(isLoading: false, isEncryptionEnabled: false);
      return BackupEncryptionUpdateOutcome.succeeded;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.backupEncryptionUpdateFailed,
        fields: {
          'operation': LogValue.name(_BackupEncryptionUpdateOperation.disable),
          'errorCode': LogValue.errorCode(
            BackupErrorType.encryptionFailed.errorCode,
          ),
          'errorType': LogValue.errorType(e),
        },
        error: e,
        stackTrace: st,
        localErrorDetail: true,
      );
      if (_isCurrent(storage, token)) {
        state = state.copyWith(
          isLoading: false,
          error: BackupErrorType.encryptionFailed,
        );
      }
      return BackupEncryptionUpdateOutcome.failed;
    }
  }

  /// Change the encryption password
  Future<BackupEncryptionUpdateOutcome> changePassword(
    String newPassword,
  ) async {
    final storage = _storage;
    final token = _buildToken!;
    state = state.copyWith(isLoading: true, error: null);
    try {
      await storage.saveBackupEncryptionKey(newPassword);
      if (!_isCurrent(storage, token)) {
        return _abandonUpdate(
          _BackupEncryptionUpdateOperation.changePassword,
          writeCompleted: true,
        );
      }

      state = state.copyWith(isLoading: false, hasEncryptionKey: true);
      return BackupEncryptionUpdateOutcome.succeeded;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.backupEncryptionUpdateFailed,
        fields: {
          'operation': LogValue.name(
            _BackupEncryptionUpdateOperation.changePassword,
          ),
          'errorCode': LogValue.errorCode(
            BackupErrorType.encryptionFailed.errorCode,
          ),
          'errorType': LogValue.errorType(e),
        },
        error: e,
        stackTrace: st,
        localErrorDetail: true,
      );
      if (_isCurrent(storage, token)) {
        state = state.copyWith(
          isLoading: false,
          error: BackupErrorType.encryptionFailed,
        );
      }
      return BackupEncryptionUpdateOutcome.failed;
    }
  }

  /// Get the stored encryption key (for backup operations)
  Future<BackupEncryptionKeyMaterial?> getEncryptionKey() async {
    await waitForResolution();
    final storage = _storage;
    final token = _buildToken!;
    final material = await storage.getBackupEncryptionKeyMaterial();
    return _isCurrent(storage, token) ? material : null;
  }

  /// Re-enable encryption when key material already exists locally.
  Future<BackupEncryptionUpdateOutcome> enableStoredEncryption() async {
    final storage = _storage;
    final token = _buildToken!;
    state = state.copyWith(isLoading: true, error: null);
    try {
      final material = await storage.getBackupEncryptionKeyMaterial();
      if (!_isCurrent(storage, token)) {
        return _abandonUpdate(
          _BackupEncryptionUpdateOperation.enableStoredKey,
          writeCompleted: false,
        );
      }
      if (material == null) {
        state = state.copyWith(
          isLoading: false,
          hasEncryptionKey: false,
          isEncryptionEnabled: false,
        );
        return BackupEncryptionUpdateOutcome.failed;
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_enabledPreferenceKey(storage), true);
      if (!_isCurrent(storage, token)) {
        return _abandonUpdate(
          _BackupEncryptionUpdateOperation.enableStoredKey,
          writeCompleted: true,
        );
      }

      state = const BackupEncryptionState(
        isEncryptionEnabled: true,
        hasEncryptionKey: true,
        isResolved: true,
      );
      return BackupEncryptionUpdateOutcome.succeeded;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.backupEncryptionUpdateFailed,
        fields: {
          'operation': LogValue.name(
            _BackupEncryptionUpdateOperation.enableStoredKey,
          ),
          'errorCode': LogValue.errorCode(
            BackupErrorType.encryptionFailed.errorCode,
          ),
          'errorType': LogValue.errorType(e),
        },
        error: e,
        stackTrace: st,
        localErrorDetail: true,
      );
      if (_isCurrent(storage, token)) {
        state = state.copyWith(
          isLoading: false,
          error: BackupErrorType.encryptionFailed,
        );
      }
      return BackupEncryptionUpdateOutcome.failed;
    }
  }

  /// Verify a password against the stored key
  Future<bool> verifyPassword(String password) async {
    final storage = _storage;
    final token = _buildToken!;
    final isValid = await storage.verifyBackupEncryptionPassword(password);
    return _isCurrent(storage, token) && isValid;
  }

  Future<void> refresh() {
    state = const BackupEncryptionState(isLoading: true);
    final resolutionCompleter = Completer<void>();
    _resolutionCompleter = resolutionCompleter;
    _resolutionError = null;
    return _load(_storage, _buildToken!, resolutionCompleter);
  }
}
