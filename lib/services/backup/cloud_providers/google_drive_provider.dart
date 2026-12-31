// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'package:unbound_platform/unbound_platform.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/local_data/local_data_identity.dart';

import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../sync/google_sign_in_initialization.dart';
import '../backup_file_service.dart';
import '../backup_models.dart';
import 'cloud_provider.dart';
import 'transport_stall.dart';

part 'google_drive_auth_client.dart';

enum _GoogleDriveUploadPhase { buffered, streamed }

/// Google Drive cloud storage provider
/// Updated for google_sign_in 7.x API
class GoogleDriveProvider extends BaseCloudProvider {
  static const _scopes = [drive.DriveApi.driveFileScope];
  static const _cachedUserPrefsKey = 'google_drive_backup_user_v1';
  static const _boundAccountPrefsKey = 'google_drive_backup_account_v1';
  static const _activeAuthorizationPrefsKey =
      'google_drive_active_authorization_v1';
  static const _defaultResumableUploadThresholdBytes = 8 * 1024 * 1024;
  static const _defaultResumableUploadChunkBytes = 8 * 1024 * 1024;
  static const _defaultMaximumListPages = 50;
  final LocalDataIdentity _identity;
  final LocalDataIdentity Function() _activeIdentity;
  final int _resumableUploadThresholdBytes;
  final int _resumableUploadChunkBytes;
  final int _maximumListPages;
  final Duration _transportStallTimeout;
  final GoogleSignInInitialization _googleSignInInitialization;

  String get _scopedCachedUserPrefsKey =>
      localDataPreferenceKey(_identity, _cachedUserPrefsKey);
  String get _scopedBoundAccountPrefsKey =>
      localDataPreferenceKey(_identity, _boundAccountPrefsKey);

  String get _identityMarker =>
      _identity.isGuest ? 'guest' : _identity.namespace!;

  final GoogleSignInPort _googleSignIn;
  drive.DriveApi? _driveApi;
  GoogleDriveRefreshingAuthClient? _ownedClient;
  int _authGeneration = 0;
  final drive.DriveApi? _testDriveApi;
  GoogleAccount? _currentUser;
  String? _backupFolderId;
  bool _initialized = false;

  /// Counter for tracking auth operations (helps correlate logs)
  static int _operationCounter = 0;
  int _getOperationId() => ++_operationCounter;

  /// Mutex to prevent concurrent auth checks (prevents multiple popups)
  /// When auth is in progress, subsequent callers wait for the same result
  Completer<bool>? _authInProgress;

  /// Cached live-token state to avoid repeated silent token probes.
  DateTime? _lastAuthCheck;
  bool? _lastAuthResult;
  static const _authCacheDuration = Duration(minutes: 5);

  GoogleDriveProvider({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
    LocalDataIdentity Function()? activeIdentity,
    @visibleForTesting drive.DriveApi? driveApi,
    @visibleForTesting
    Duration transportStallTimeout = backupTransportStallTimeout,
    @visibleForTesting
    int resumableUploadThresholdBytes = _defaultResumableUploadThresholdBytes,
    @visibleForTesting
    int resumableUploadChunkBytes = _defaultResumableUploadChunkBytes,
    @visibleForTesting int maximumListPages = _defaultMaximumListPages,
    GoogleSignInPort? googleSignInPort,
    @visibleForTesting GoogleSignInInitialization? googleSignInInitialization,
  }) : _identity = identity,
       _transportStallTimeout = transportStallTimeout,
       _activeIdentity = activeIdentity ?? (() => identity),
       _resumableUploadThresholdBytes = resumableUploadThresholdBytes,
       _resumableUploadChunkBytes = resumableUploadChunkBytes,
       _maximumListPages = maximumListPages,
       _googleSignIn = googleSignInPort ?? platformGoogleAuth.native,
       _googleSignInInitialization =
           googleSignInInitialization ??
           GoogleSignInInitialization.ownerFor(googleSignInPort),
       _driveApi = driveApi,
       _testDriveApi = driveApi {
    if (transportStallTimeout <= Duration.zero) {
      throw ArgumentError.value(
        transportStallTimeout,
        'transportStallTimeout',
        'must be positive',
      );
    }
    if (resumableUploadThresholdBytes < 1) {
      throw ArgumentError.value(
        resumableUploadThresholdBytes,
        'resumableUploadThresholdBytes',
      );
    }
    // Let the package validate the required 256 KiB chunk multiple once here.
    drive.ResumableUploadOptions(chunkSize: resumableUploadChunkBytes);
    if (maximumListPages < 1) {
      throw ArgumentError.value(
        maximumListPages,
        'maximumListPages',
        'must be positive',
      );
    }
  }

  Future<T> _step<T>(Future<T> operation) =>
      boundedTransportStep(operation, within: _transportStallTimeout);

  Future<T> _authStep<T>(Future<T> operation) => classifiedTransportStep(
    operation,
    within: _transportStallTimeout,
    outcome: BackupErrorType.cloudAuthOutcomeUnknown,
  );

  bool get _capturedIdentityIsActive {
    try {
      return _activeIdentity() == _identity;
    } catch (_) {
      return false;
    }
  }

  @override
  CloudProviderType get type => CloudProviderType.googleDrive;

  @override
  String get displayName => 'Google Drive';

  @override
  String get iconAsset => 'assets/icons/google_drive.png';

  @override
  String get backupFolderName => _identity.isGuest
      ? 'UnboundChat Backups'
      : 'UnboundChat Backups - ${_identity.namespace}';

  /// Ensure GoogleSignIn is initialized before use
  Future<void> _ensureInitialized() async {
    if (_initialized) return;

    try {
      await _authStep(_googleSignInInitialization.ensureInitialized());
      _initialized = true;
      AppLogger.instance.event(
        LogEvents.backupProviderInitializeOk,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
      );
    } catch (e) {
      if (e is BackupException &&
          e.type == BackupErrorType.cloudAuthOutcomeUnknown) {
        rethrow;
      }
      AppLogger.instance.event(
        LogEvents.backupProviderInitializeFailed,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  @override
  Future<bool> isAuthenticated() async {
    if (!_googleSignIn.supported) return false;
    final opId = _getOperationId();
    final now = DateTime.now();

    if (!await _authorizationMatchesBinding()) {
      _clearAuthState(opId);
      AppLogger.instance.event(
        LogEvents.backupProviderAuthBlocked,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'reason': LogValue.token('unbound_partition'),
        },
      );
      return false;
    }

    if (_driveApi != null) return true;

    if (_lastAuthCheck != null &&
        _lastAuthResult != null &&
        now.difference(_lastAuthCheck!) < _authCacheDuration) {
      return _lastAuthResult!;
    }

    if (_authInProgress != null) {
      return _authInProgress!.future;
    }

    final completer = Completer<bool>();
    completer.future.ignore();
    _authInProgress = completer;

    try {
      await _ensureInitialized();
      await _initDriveApi(opId: opId, promptIfNecessary: false);
      final isAuthorized =
          _driveApi != null && await _authorizationMatchesBinding();
      if (!isAuthorized) {
        _clearAuthState(opId);
      }
      _lastAuthCheck = now;
      _lastAuthResult = isAuthorized;
      completer.complete(isAuthorized);
      return isAuthorized;
    } catch (e) {
      if (e is BackupException &&
          e.type == BackupErrorType.cloudAuthOutcomeUnknown) {
        // A passive probe cannot prove that authorization was lost.
        completer.completeError(e);
        rethrow;
      }
      if (e is! BackupException || e.type != BackupErrorType.cloudAuthFailed) {
        AppLogger.instance.event(
          LogEvents.backupProviderAuthFailed,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'phase': LogValue.token('passive_check'),
          },
          error: e,
          localErrorDetail: true,
        );
      }
      _lastAuthCheck = now;
      _lastAuthResult = false;
      if (!completer.isCompleted) completer.complete(false);
      return false;
    } finally {
      _authInProgress = null;
    }
  }

  @override
  Future<AuthResult> signIn() async {
    if (!_googleSignIn.supported) {
      return AuthResult.error('Google authorization is not available');
    }
    final opId = _getOperationId();
    AppLogger.instance.event(
      LogEvents.backupProviderSignInStarted,
      fields: {
        'provider': LogValue.name(CloudProviderType.googleDrive),
        'phase': LogValue.token('interactive_request'),
      },
    );

    // Clear any stale auth state before starting fresh sign-in
    _clearAuthState(opId);

    try {
      await _ensureInitialized();

      // Check if platform supports interactive authentication
      if (!_googleSignIn.supportsAuthenticate()) {
        AppLogger.instance.event(
          LogEvents.backupProviderSignInBlocked,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'reason': LogValue.token('platform_unsupported'),
          },
        );
        return AuthResult.error(
          'Interactive sign-in not supported on this platform',
        );
      }

      // Perform interactive authentication. Provide the Drive scope as a hint
      // so platforms that support combined auth+authorization can avoid a
      // second consent prompt.
      AppLogger.instance.event(
        LogEvents.backupProviderSignInProgress,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('account_prompt'),
        },
      );
      _currentUser = await _authStep(
        _googleSignIn.authenticate(scopeHint: _scopes),
      );
      AppLogger.instance.event(
        LogEvents.backupProviderSignInProgress,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('account_selected'),
        },
      );
      if (!_capturedIdentityIsActive) {
        await _discardStaleSignIn(opId);
        return AuthResult.error(
          'The active local data account changed during Google Drive sign-in',
        );
      }

      await _initDriveApi(opId: opId, promptIfNecessary: true);
      if (!_capturedIdentityIsActive) {
        await _discardStaleSignIn(opId);
        return AuthResult.error(
          'The active local data account changed during Google Drive sign-in',
        );
      }
      await _persistAuthorizationBinding(_currentUser!);
      await _cacheCurrentUser();
      if (!_capturedIdentityIsActive) {
        await _discardStaleSignIn(opId);
        return AuthResult.error(
          'The active local data account changed during Google Drive sign-in',
        );
      }

      // Update cache after successful sign-in
      _lastAuthCheck = DateTime.now();
      _lastAuthResult = true;

      AppLogger.instance.event(
        LogEvents.backupProviderSignInOk,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
      );
      return AuthResult.success();
    } on GoogleAuthException catch (e) {
      if (!_capturedIdentityIsActive) {
        await _discardStaleSignIn(opId);
      }
      if (e.code == GoogleAuthErrorCode.canceled ||
          e.code == GoogleAuthErrorCode.interrupted) {
        AppLogger.instance.event(
          LogEvents.backupProviderSignInCancelled,
          fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
          error: e,
        );
        return AuthResult.cancelled();
      }
      AppLogger.instance.event(
        LogEvents.backupProviderSignInFailed,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      return AuthResult.error(e.toString());
    } catch (e) {
      if (!_capturedIdentityIsActive) {
        await _discardStaleSignIn(opId);
      }
      AppLogger.instance.event(
        e is BackupException &&
                e.type == BackupErrorType.cloudAuthOutcomeUnknown
            ? LogEvents.backupProviderSignInOutcomeUnknownDegraded
            : LogEvents.backupProviderSignInFailed,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      return AuthResult.error(
        e is BackupException ? e.message : e.toString(),
        errorType: e is BackupException ? e.type : null,
      );
    }
  }

  Future<AuthResult> ensureAuthenticated({
    required bool allowUserInteraction,
  }) async {
    if (await isAuthenticated()) {
      return AuthResult.success();
    }

    if (!allowUserInteraction) {
      return AuthResult.error('Google Drive is not authenticated');
    }

    return signIn();
  }

  @override
  Future<void> signOut() async {
    final opId = _getOperationId();
    final ownsActiveAuthorization = await _activeAuthorizationMatchesBinding();

    try {
      if (ownsActiveAuthorization) {
        if (!_googleSignIn.supported) {
          // Dropping local state cannot prove that Google's grant was revoked.
          throw const BackupException(
            'Google authorization cannot be revoked on this device',
            BackupErrorType.cloudAuthOutcomeUnknown,
          );
        }
        await _ensureInitialized();
        await _authStep(_googleSignIn.disconnect());
      }
      AppLogger.instance.event(
        LogEvents.backupProviderSignOutOk,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
      );
    } catch (e) {
      AppLogger.instance.event(
        e is BackupException &&
                e.type == BackupErrorType.cloudAuthOutcomeUnknown
            ? LogEvents.backupProviderSignOutOutcomeUnknownDegraded
            : LogEvents.backupProviderSignOutFailed,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      if (e is BackupException &&
          e.type == BackupErrorType.cloudAuthOutcomeUnknown) {
        rethrow;
      }
    } finally {
      _clearAuthState(opId);
      await _clearPersistedAuthorization(clearActive: ownsActiveAuthorization);
      await _clearCachedUser();
    }
  }

  /// Clear all cached auth state (call after sign-out or when forcing re-auth)
  void _clearAuthState(int opId) {
    _authGeneration++;
    AppLogger.instance.event(
      LogEvents.backupProviderAuthStateObserved,
      fields: {
        'provider': LogValue.name(CloudProviderType.googleDrive),
        'phase': LogValue.token('clear'),
      },
    );
    _currentUser = null;
    _driveApi = _testDriveApi;
    final client = _ownedClient;
    _ownedClient = null;
    // Reset retires this account's transport as well as its API. Closing aborts
    // active requests; their existing transfer boundaries report UNKNOWN.
    client?.close();
    _backupFolderId = null;
    _authInProgress = null;
    _lastAuthCheck = null;
    _lastAuthResult = null;
  }

  Future<void> _discardStaleSignIn(int opId) async {
    _clearAuthState(opId);
    await _clearPersistedAuthorization(clearActive: false);
    await _clearCachedUser();
    AppLogger.instance.event(
      LogEvents.backupProviderAuthStateObserved,
      fields: {
        'provider': LogValue.name(CloudProviderType.googleDrive),
        'phase': LogValue.token('discard_stale'),
      },
    );
  }

  String _accountFingerprint(String accountId) => sha256
      .convert(
        utf8.encode('unboundchat-google-drive-account-v1\u0000$accountId'),
      )
      .toString();

  Map<String, dynamic>? _readActiveAuthorization(SharedPreferences prefs) {
    final raw = prefs.getString(_activeAuthorizationPrefsKey);
    if (raw == null) return null;
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _activeAuthorizationMatchesBinding() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final boundAccount = prefs.getString(_scopedBoundAccountPrefsKey);
      if (boundAccount == null) return false;
      final active = _readActiveAuthorization(prefs);
      return active?['identity'] == _identityMarker &&
          active?['account'] == boundAccount;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderAuthorizationFailed,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('verify'),
        },
        error: e,
        localErrorDetail: true,
      );
      return false;
    }
  }

  Future<bool> _authorizationMatchesBinding() =>
      _activeAuthorizationMatchesBinding();

  Future<void> _persistAuthorizationBinding(GoogleAccount account) async {
    if (!_capturedIdentityIsActive) {
      throw const BackupException(
        'The active local data account changed during Google Drive sign-in',
        BackupErrorType.cloudAuthFailed,
      );
    }
    final prefs = await SharedPreferences.getInstance();
    if (!_capturedIdentityIsActive) {
      throw const BackupException(
        'The active local data account changed during Google Drive sign-in',
        BackupErrorType.cloudAuthFailed,
      );
    }
    final fingerprint = _accountFingerprint(account.id);
    final activeValue = jsonEncode({
      'identity': _identityMarker,
      'account': fingerprint,
    });
    final previousActive = prefs.getString(_activeAuthorizationPrefsKey);
    final bound = await prefs.setString(
      _scopedBoundAccountPrefsKey,
      fingerprint,
    );
    if (!bound || !_capturedIdentityIsActive) {
      if (prefs.getString(_scopedBoundAccountPrefsKey) == fingerprint) {
        await prefs.remove(_scopedBoundAccountPrefsKey);
      }
      throw const BackupException(
        'Failed to save Google Drive account association',
        BackupErrorType.cloudAuthFailed,
      );
    }
    final active = await prefs.setString(
      _activeAuthorizationPrefsKey,
      activeValue,
    );
    if (!active || !_capturedIdentityIsActive) {
      if (prefs.getString(_scopedBoundAccountPrefsKey) == fingerprint) {
        await prefs.remove(_scopedBoundAccountPrefsKey);
      }
      if (prefs.getString(_activeAuthorizationPrefsKey) == activeValue) {
        if (previousActive == null) {
          await prefs.remove(_activeAuthorizationPrefsKey);
        } else {
          await prefs.setString(_activeAuthorizationPrefsKey, previousActive);
        }
      }
      throw const BackupException(
        'Failed to save Google Drive account association',
        BackupErrorType.cloudAuthFailed,
      );
    }
  }

  Future<void> _clearPersistedAuthorization({required bool clearActive}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_scopedBoundAccountPrefsKey);
      if (clearActive) {
        await prefs.remove(_activeAuthorizationPrefsKey);
      }
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderAuthorizationFailed,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('clear'),
        },
        error: e,
        localErrorDetail: true,
      );
    }
  }

  Future<drive.DriveApi> _requireDriveApi() async {
    final api = _driveApi;
    if (api != null && await _authorizationMatchesBinding()) return api;

    _clearAuthState(_getOperationId());
    throw const BackupException(
      'Not authenticated with Google Drive',
      BackupErrorType.cloudAuthFailed,
    );
  }

  @override
  Future<CloudUserInfo?> getUserInfo() async {
    if (_currentUser == null) return getCachedUserInfo();

    return CloudUserInfo(
      email: _currentUser!.email,
      displayName: _currentUser!.displayName,
      photoUrl: _currentUser!.photoUrl,
    );
  }

  Future<CloudUserInfo?> getCachedUserInfo() async {
    if (!_googleSignIn.supported) return null;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_scopedCachedUserPrefsKey);
      if (raw == null) return null;
      final json = jsonDecode(raw) as Map<String, dynamic>;
      return CloudUserInfo(
        email: json['email'] as String?,
        displayName: json['display_name'] as String?,
        photoUrl: json['photo_url'] as String?,
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderCacheDegraded,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('read'),
        },
        error: e,
      );
      return null;
    }
  }

  @override
  Future<StorageQuota?> getStorageQuota() async {
    final api = await _requireDriveApi();
    try {
      final about = await classifiedTransportStep(
        api.about.get($fields: 'storageQuota'),
        within: _transportStallTimeout,
        outcome: BackupErrorType.storageQuotaOutcomeUnknown,
      );
      final quota = about.storageQuota;

      if (quota?.limit == null || quota?.usage == null) {
        return null;
      }

      return StorageQuota(
        usedBytes: int.parse(quota!.usage!),
        totalBytes: int.parse(quota.limit!),
      );
    } catch (e) {
      if (e is BackupException &&
          (e.type == BackupErrorType.cloudAuthOutcomeUnknown ||
              e.type == BackupErrorType.storageQuotaOutcomeUnknown)) {
        rethrow;
      }
      AppLogger.instance.event(
        LogEvents.backupProviderQuotaFailed,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      return null;
    }
  }

  @override
  Future<String> uploadBackup({
    required String fileName,
    required Uint8List data,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    final api = await _requireDriveApi();

    try {
      // Ensure backup folder exists
      final folderId = await _getOrCreateBackupFolder(api);

      // Create file metadata
      final fileMetadata = drive.File()
        ..name = fileName
        ..parents = [folderId]
        ..mimeType = 'application/octet-stream'
        ..description =
            'UnboundChat backup created on ${DateTime.now().toIso8601String()}';

      // Create media for upload
      final media = drive.Media(Stream.value(data), data.length);

      // Track progress manually since the API doesn't provide it
      final totalSize = data.length;

      // Upload file
      final result = await boundedTransportStep(
        api.files.create(
          fileMetadata,
          uploadMedia: media,
          uploadOptions: _uploadOptionsForSize(data.length),
        ),
        within: backupBlockStallTimeout(data.length, _transportStallTimeout),
        onTimeout: LogEvents.backupProviderUploadOutcomeUnknownDegraded,
      );

      // Report completion
      onProgress?.call(totalSize, totalSize);

      if (result.id == null) {
        throw const BackupException(
          'Failed to upload backup: no file ID returned',
          BackupErrorType.cloudUploadOutcomeUnknown,
        );
      }

      AppLogger.instance.event(
        LogEvents.backupProviderUploadOk,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.name(_GoogleDriveUploadPhase.buffered),
        },
      );
      return result.id!;
    } catch (e) {
      if (e is BackupException) rethrow;
      AppLogger.instance.event(
        LogEvents.backupProviderUploadOutcomeUnknownDegraded,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.name(_GoogleDriveUploadPhase.buffered),
        },
        error: e,
        localErrorDetail: true,
      );
      throw BackupException(
        'Failed to upload backup to Google Drive: $e',
        BackupErrorType.cloudUploadOutcomeUnknown,
        e,
      );
    }
  }

  @override
  Future<String> uploadBackupStream({
    required String fileName,
    required Stream<List<int>> dataStream,
    required int fileSize,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    final api = await _requireDriveApi();

    try {
      final folderId = await _getOrCreateBackupFolder(api);

      final fileMetadata = drive.File()
        ..name = fileName
        ..parents = [folderId]
        ..mimeType = 'application/octet-stream'
        ..description =
            'UnboundChat backup created on '
            '${DateTime.now().toIso8601String()}';

      // Wrap stream to track upload progress
      // googleapis pauses the source during each resumable chunk request.
      final resumable = fileSize >= _resumableUploadThresholdBytes;
      final guard = BackupStallGuard(
        backupBlockStallTimeout(
          resumable ? _resumableUploadChunkBytes : fileSize,
          _transportStallTimeout,
        ),
      );
      int uploaded = 0;
      final trackedStream =
          backupUploadChunks(dataStream, _resumableUploadChunkBytes).map((
            chunk,
          ) {
            if (chunk.isNotEmpty) guard.touch();
            uploaded += chunk.length;
            onProgress?.call(uploaded, fileSize);
            return chunk;
          });

      // Stream directly to Drive API — never loads full file
      // into memory (critical for 200MB+ backups on mobile)
      final media = drive.Media(trackedStream, fileSize);

      final result = await guard.run(
        api.files.create(
          fileMetadata,
          uploadMedia: media,
          uploadOptions: _uploadOptionsForSize(fileSize),
        ),
      );

      onProgress?.call(fileSize, fileSize);

      if (result.id == null) {
        throw const BackupException(
          'Failed to upload backup: no file ID returned',
          BackupErrorType.cloudUploadOutcomeUnknown,
        );
      }

      AppLogger.instance.event(
        LogEvents.backupProviderUploadOk,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.name(_GoogleDriveUploadPhase.streamed),
        },
      );
      return result.id!;
    } catch (e) {
      if (e is BackupException) rethrow;
      AppLogger.instance.event(
        LogEvents.backupProviderUploadOutcomeUnknownDegraded,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.name(_GoogleDriveUploadPhase.streamed),
        },
        error: e,
        localErrorDetail: true,
      );
      throw BackupException(
        'Failed to upload backup to Google Drive: $e',
        BackupErrorType.cloudUploadOutcomeUnknown,
        e,
      );
    }
  }

  drive.UploadOptions _uploadOptionsForSize(int fileSize) {
    if (fileSize < _resumableUploadThresholdBytes) {
      return drive.UploadOptions.defaultOptions;
    }
    return drive.ResumableUploadOptions(
      numberOfAttempts: 5,
      chunkSize: _resumableUploadChunkBytes,
    );
  }

  @override
  Future<List<CloudBackupInfo>> listBackups() async {
    final api = await _requireDriveApi();

    try {
      final folderId = await _getOrCreateBackupFolder(api);

      final backups = <CloudBackupInfo>[];
      String? pageToken;
      final seenPageTokens = <String>{};

      for (var page = 0; page < _maximumListPages; page++) {
        final response = await _step(
          api.files.list(
            q: "'$folderId' in parents and trashed = false",
            orderBy: 'createdTime desc',
            $fields:
                'nextPageToken, '
                'files(id, name, createdTime, size, description)',
            pageSize: 100,
            pageToken: pageToken,
          ),
        );

        for (final file in response.files ?? []) {
          if (file.id != null && file.name != null) {
            // Extract device name from description if available
            String? deviceName;
            if (file.description != null) {
              // Try to parse device info from description
              final match = RegExp(
                r'Device: (.+)',
              ).firstMatch(file.description ?? '');
              deviceName = match?.group(1);
            }

            backups.add(
              CloudBackupInfo(
                id: file.id!,
                fileName: file.name!,
                // Google Drive returns UTC time, convert to local
                createdAt: file.createdTime?.toLocal() ?? DateTime.now(),
                creationTimeKnown: file.createdTime != null,
                fileSize: int.tryParse(file.size ?? '0') ?? 0,
                deviceName: deviceName,
              ),
            );
          }
        }

        final nextPageToken = response.nextPageToken;
        if (nextPageToken == null || nextPageToken.isEmpty) {
          return backups;
        }
        if (!seenPageTokens.add(nextPageToken)) {
          throw const BackupException(
            'Google Drive backup listing repeated a page token',
            BackupErrorType.remoteListOutcomeUnknown,
          );
        }
        pageToken = nextPageToken;
      }

      throw const BackupException(
        'Google Drive backup listing exceeded the page bound',
        BackupErrorType.remoteListOutcomeUnknown,
      );
    } catch (e) {
      if (e is BackupException) rethrow;
      AppLogger.instance.event(
        LogEvents.backupProviderListOutcomeUnknownDegraded,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      throw BackupException(
        'Failed to list backups from Google Drive: $e',
        BackupErrorType.remoteListOutcomeUnknown,
        e,
      );
    }
  }

  @override
  Future<Uint8List> downloadBackup({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    final api = await _requireDriveApi();

    try {
      final fileMeta =
          await _step(api.files.get(fileId, $fields: 'size')) as drive.File;
      final declaredSize = fileMeta.size == null
          ? null
          : int.tryParse(fileMeta.size!);
      if (declaredSize == null ||
          declaredSize <= 0 ||
          declaredSize > BackupFileService.maximumBackupSizeBytes) {
        throw const BackupException(
          'Google Drive backup has unsupported size metadata',
          BackupErrorType.cloudDownloadFailed,
        );
      }

      final response =
          await _step(
                api.files.get(
                  fileId,
                  downloadOptions: drive.DownloadOptions.fullMedia,
                ),
              )
              as drive.Media;
      if (response.length == null || response.length != declaredSize) {
        throw const BackupException(
          'Google Drive backup size metadata did not match the download',
          BackupErrorType.cloudDownloadFailed,
        );
      }

      final chunks = BytesBuilder(copy: false);
      var downloaded = 0;
      await for (final chunk in stallBoundedBytes(
        response.stream,
        _transportStallTimeout,
      )) {
        if (chunk.length > declaredSize - downloaded ||
            chunk.length >
                BackupFileService.maximumBackupSizeBytes - downloaded) {
          throw const BackupException(
            'Google Drive backup exceeded its declared size',
            BackupErrorType.cloudDownloadFailed,
          );
        }
        chunks.add(chunk);
        downloaded += chunk.length;
        onProgress?.call(downloaded, declaredSize);
      }
      if (downloaded != declaredSize) {
        throw const BackupException(
          'Google Drive backup size did not match its metadata',
          BackupErrorType.cloudDownloadFailed,
        );
      }
      return chunks.takeBytes();
    } on BackupException {
      rethrow;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderDownloadOutcomeUnknownDegraded,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      throw BackupException(
        'Failed to download backup from Google Drive',
        BackupErrorType.cloudDownloadOutcomeUnknown,
        e,
      );
    }
  }

  @override
  Future<Stream<List<int>>> downloadBackupStream({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    final api = await _requireDriveApi();
    final meta =
        await _step(api.files.get(fileId, $fields: 'size')) as drive.File;
    final size = int.tryParse(meta.size ?? '');
    if (size == null ||
        size <= 0 ||
        size > BackupFileService.maximumDiskBackupSizeBytes) {
      throw const BackupException(
        'Google Drive backup has unsupported size metadata',
        BackupErrorType.cloudDownloadFailed,
      );
    }
    final media =
        await _step(
              api.files.get(
                fileId,
                downloadOptions: drive.DownloadOptions.fullMedia,
              ),
            )
            as drive.Media;
    if (media.length != size) {
      throw const BackupException(
        'Google Drive backup size metadata did not match the download',
        BackupErrorType.cloudDownloadFailed,
      );
    }
    Stream<List<int>> body() async* {
      var received = 0;
      try {
        await for (final chunk in stallBoundedBytes(
          media.stream,
          _transportStallTimeout,
        )) {
          if (chunk.length > size - received) {
            throw const BackupException(
              'Google Drive backup exceeded its declared size',
              BackupErrorType.cloudDownloadFailed,
            );
          }
          received += chunk.length;
          onProgress?.call(received, size);
          yield chunk;
        }
        if (received != size) {
          throw const BackupException(
            'Google Drive backup size did not match its metadata',
            BackupErrorType.cloudDownloadFailed,
          );
        }
      } on TimeoutException catch (error) {
        throw BackupException(
          'Backup transport outcome is unknown',
          BackupErrorType.cloudDownloadOutcomeUnknown,
          error,
        );
      }
    }

    return body();
  }

  @override
  Future<void> deleteBackup(String fileId) async {
    final api = await _requireDriveApi();

    try {
      await _step(api.files.delete(fileId));
      AppLogger.instance.event(
        LogEvents.backupProviderDeleteOk,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
      );
    } catch (e) {
      if (e is BackupException &&
          e.type == BackupErrorType.cloudAuthOutcomeUnknown) {
        rethrow;
      }
      AppLogger.instance.event(
        LogEvents.backupProviderDeleteOutcomeUnknownDegraded,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      throw BackupException(
        'Failed to delete backup from Google Drive: $e',
        BackupErrorType.remoteDeleteOutcomeUnknown,
        e,
      );
    }
  }

  /// Initialize the Drive API with authenticated client
  ///
  /// Uses two-phase auth to avoid repeated auth popups:
  /// 1. First try silent refresh (promptIfNecessary: false)
  /// 2. Only fall back to prompting if silent refresh fails
  Future<void> _initDriveApi({int? opId, bool promptIfNecessary = true}) async {
    opId ??= _getOperationId();
    final authGeneration = _authGeneration;

    // OPTIMIZATION: Skip if Drive API is already initialized
    if (_driveApi != null) {
      AppLogger.instance.event(
        LogEvents.backupProviderApiObserved,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('already_initialized'),
        },
      );
      return;
    }

    final authClient =
        _currentUser?.authorizationClient ?? _googleSignIn.authorizationClient;

    AppLogger.instance.event(
      LogEvents.backupProviderApiStarted,
      fields: {
        'provider': LogValue.name(CloudProviderType.googleDrive),
        'phase': LogValue.token('initialize'),
      },
    );

    try {
      // Phase 1: Try silent token refresh first (no UI)
      // This works if user has already granted Drive scope previously
      AppLogger.instance.event(
        LogEvents.backupProviderApiStarted,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('silent_auth'),
        },
      );
      var headers = await _authStep(
        authClient.authorizationHeaders(_scopes, promptIfNecessary: false),
      );
      AppLogger.instance.event(
        LogEvents.backupProviderApiObserved,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('silent_auth'),
          'authorized': LogValue.flag(headers != null),
        },
      );

      // Phase 2: If silent refresh fails, prompt for consent
      // This should only happen on first-time Drive access
      if (headers == null) {
        if (promptIfNecessary) {
          AppLogger.instance.event(
            LogEvents.backupProviderApiStarted,
            fields: {
              'provider': LogValue.name(CloudProviderType.googleDrive),
              'phase': LogValue.token('consent_prompt'),
            },
          );
          headers = await _authStep(
            authClient.authorizationHeaders(_scopes, promptIfNecessary: true),
          );
          AppLogger.instance.event(
            LogEvents.backupProviderApiObserved,
            fields: {
              'provider': LogValue.name(CloudProviderType.googleDrive),
              'phase': LogValue.token('consent_prompt'),
              'authorized': LogValue.flag(headers != null),
            },
          );
        } else {
          AppLogger.instance.event(
            LogEvents.backupProviderApiObserved,
            fields: {
              'provider': LogValue.name(CloudProviderType.googleDrive),
              'phase': LogValue.token('prompt_skipped'),
            },
          );
        }
      }

      if (headers == null) {
        AppLogger.instance.event(
          LogEvents.backupProviderApiBlocked,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'reason': LogValue.token('permission_denied'),
          },
        );
        throw const BackupException(
          'Google Drive access was not authorized. Please grant permission to '
          'access Google Drive when prompted.',
          BackupErrorType.cloudAuthFailed,
        );
      }

      if (authGeneration != _authGeneration) {
        AppLogger.instance.event(
          LogEvents.backupProviderApiBlocked,
          fields: {
            'provider': LogValue.name(CloudProviderType.googleDrive),
            'reason': LogValue.token('authorization_reset'),
          },
        );
        throw const BackupException(
          'Not authenticated with Google Drive',
          BackupErrorType.cloudAuthFailed,
        );
      }

      // Another check may have installed this generation's client while the
      // token lookup was suspended. Reuse it instead of losing its ownership.
      if (_driveApi != null) return;

      // Use refreshing auth client that auto-refreshes tokens
      final client = GoogleDriveRefreshingAuthClient(
        headers,
        authClient,
        _scopes,
        opId,
        transportStallTimeout: _transportStallTimeout,
      );
      _ownedClient = client;
      _driveApi = drive.DriveApi(client);
      AppLogger.instance.event(
        LogEvents.backupProviderApiOk,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
      );
    } on TimeoutException catch (e) {
      throw BackupException(
        'Google Drive authorization outcome is unknown',
        BackupErrorType.cloudAuthOutcomeUnknown,
        e,
      );
    } catch (e) {
      if (e is BackupException) rethrow;
      AppLogger.instance.event(
        LogEvents.backupProviderApiFailed,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      throw BackupException(
        'Failed to authorize Google Drive access: $e',
        BackupErrorType.cloudAuthFailed,
        e,
      );
    }
  }

  Future<void> _cacheCurrentUser() async {
    final user = _currentUser;
    if (user == null) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _scopedCachedUserPrefsKey,
        jsonEncode({
          'email': user.email,
          'display_name': user.displayName,
          'photo_url': user.photoUrl,
        }),
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderCacheDegraded,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('write'),
        },
        error: e,
      );
    }
  }

  Future<void> _clearCachedUser() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_scopedCachedUserPrefsKey);
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderCacheDegraded,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'phase': LogValue.token('clear'),
        },
        error: e,
      );
    }
  }

  /// Get or create the backup folder in Google Drive
  Future<String> _getOrCreateBackupFolder(drive.DriveApi api) async {
    // Return cached folder ID if available
    if (_backupFolderId != null) {
      return _backupFolderId!;
    }

    try {
      // Search for existing folder
      final response = await _step(
        api.files.list(
          q:
              "mimeType = 'application/vnd.google-apps.folder' "
              "and name = '$backupFolderName' "
              "and trashed = false",
          $fields: 'files(id, name)',
        ),
      );

      if (response.files != null && response.files!.isNotEmpty) {
        _backupFolderId = response.files!.first.id;
        return _backupFolderId!;
      }

      // Create new folder
      final folderMetadata = drive.File()
        ..name = backupFolderName
        ..mimeType = 'application/vnd.google-apps.folder'
        ..description = 'Backup folder for UnboundChat app';

      final folder = await _step(api.files.create(folderMetadata));

      if (folder.id == null) {
        throw const BackupException(
          'Failed to create backup folder in Google Drive',
          BackupErrorType.remoteListOutcomeUnknown,
        );
      }

      _backupFolderId = folder.id;
      AppLogger.instance.event(
        LogEvents.backupProviderFolderOk,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
      );
      return _backupFolderId!;
    } on TimeoutException {
      rethrow;
    } catch (e) {
      if (e is BackupException) rethrow;
      throw BackupException(
        'Failed to access backup folder in Google Drive: $e',
        BackupErrorType.remoteListOutcomeUnknown,
        e,
      );
    }
  }

  /// Clean up old backups, keeping only the specified count
  Future<void> cleanupOldBackups(int keepCount) async {
    try {
      final backups = await BackupFileService.ownedCloudBackups(
        await listBackups(),
        identity: _identity,
      );
      if (backups.length <= keepCount) return;

      // Delete oldest backups beyond the keep count
      for (int i = keepCount; i < backups.length; i++) {
        await deleteBackup(backups[i].id);
      }

      AppLogger.instance.event(
        LogEvents.backupProviderRetentionOk,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'deletedCount': LogValue.count(backups.length - keepCount),
        },
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderRetentionFailed,
        fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
        error: e,
        localErrorDetail: true,
      );
      // Don't throw - cleanup is not critical
    }
  }
}
