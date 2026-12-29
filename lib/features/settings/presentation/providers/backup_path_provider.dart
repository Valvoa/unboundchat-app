// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/platform_ui.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/utils/app_directories.dart';

/// State for custom backup path configuration (desktop only)
class BackupPathState {
  final String? customPath;
  final String defaultPath;
  final bool isLoading;

  const BackupPathState({
    this.customPath,
    this.defaultPath = '',
    this.isLoading = true,
  });

  /// The effective path to use for backups
  String get effectivePath => customPath ?? defaultPath;

  /// Whether a custom path is configured
  bool get isCustom => customPath != null;

  BackupPathState copyWith({
    String? customPath,
    String? defaultPath,
    bool? isLoading,
    bool clearCustomPath = false,
  }) {
    return BackupPathState(
      customPath: clearCustomPath ? null : (customPath ?? this.customPath),
      defaultPath: defaultPath ?? this.defaultPath,
      isLoading: isLoading ?? this.isLoading,
    );
  }
}

/// Notifier for managing custom backup path on desktop
class BackupPathNotifier extends Notifier<BackupPathState> {
  static const _prefsKey = 'custom_backup_path';
  late LocalDataIdentity _identity;
  Object? _buildToken;

  @override
  BackupPathState build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    _identity = identity;
    _buildToken = token;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _initialize(identity, token);
    return const BackupPathState();
  }

  Future<void> _initialize(LocalDataIdentity identity, Object token) async {
    // Get the default backup directory
    final defaultDir = await AppDirectories.getBackupsDirectory(
      identity: identity,
    );
    final defaultPath = defaultDir.path;
    if (_identity != identity || !identical(_buildToken, token)) return;

    // On mobile, only use default path (sandboxed storage)
    if (!PlatformUI.isDesktop) {
      state = BackupPathState(defaultPath: defaultPath, isLoading: false);
      return;
    }

    // On desktop, load custom path from preferences
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    final customPath = prefs.getString(
      localDataPreferenceKey(identity, _prefsKey),
    );
    if (_identity != identity || !identical(_buildToken, token)) return;
    state = BackupPathState(
      customPath: customPath,
      defaultPath: defaultPath,
      isLoading: false,
    );
  }

  /// Set a custom backup path
  Future<void> setCustomPath(String path) async {
    final token = _buildToken!;
    final identity = _identity;
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    await prefs.setString(localDataPreferenceKey(identity, _prefsKey), path);
    if (_identity == identity && identical(_buildToken, token)) {
      state = state.copyWith(customPath: path);
    }
  }

  /// Clear the custom path and revert to default
  Future<void> clearCustomPath() async {
    final identity = _identity;
    final token = _buildToken!;
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    await prefs.remove(localDataPreferenceKey(identity, _prefsKey));
    if (_identity == identity && identical(_buildToken, token)) {
      state = state.copyWith(clearCustomPath: true);
    }
  }
}

/// Provider for backup path configuration
final backupPathProvider =
    NotifierProvider<BackupPathNotifier, BackupPathState>(
      BackupPathNotifier.new,
    );
