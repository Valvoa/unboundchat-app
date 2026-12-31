// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'backup_workspace_inventory.dart';

/// Types of cloud storage providers
enum CloudProviderType {
  googleDrive,
  s3,
  networkShare,
  oneDrive, // Future
  iCloud, // Future
  dropbox, // Future
}

/// Beginner-facing presets for common S3-compatible backup providers.
enum S3BackupPreset { cloudflareR2, amazonS3, backblazeB2, other }

S3BackupPreset _s3BackupPresetFromName(String? name) {
  return S3BackupPreset.values.firstWhere(
    (preset) => preset.name == name,
    orElse: () => S3BackupPreset.other,
  );
}

/// Frequency options for scheduled backups
enum BackupFrequency { daily, weekly, monthly }

/// Result of a cloud authentication attempt
class AuthResult {
  final bool success;
  final String? error;
  final bool cancelled;

  /// Typed reason when authorization did not finish with a known result.
  final BackupErrorType? errorType;

  const AuthResult._({
    required this.success,
    this.error,
    this.cancelled = false,
    this.errorType,
  });

  factory AuthResult.success() => const AuthResult._(success: true);
  factory AuthResult.cancelled() =>
      const AuthResult._(success: false, cancelled: true);
  factory AuthResult.error(String message, {BackupErrorType? errorType}) =>
      AuthResult._(success: false, error: message, errorType: errorType);
}

/// User info from cloud provider
class CloudUserInfo {
  final String? email;
  final String? displayName;
  final String? photoUrl;

  const CloudUserInfo({this.email, this.displayName, this.photoUrl});
}

/// Storage quota information
class StorageQuota {
  final int usedBytes;
  final int totalBytes;

  const StorageQuota({required this.usedBytes, required this.totalBytes});

  double get usedPercentage =>
      totalBytes > 0 ? (usedBytes / totalBytes) * 100 : 0;

  String get usedFormatted => _formatBytes(usedBytes);
  String get totalFormatted => _formatBytes(totalBytes);

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}

/// User-configured S3-compatible backup destination settings.
class S3BackupConfig {
  static const prefsKey = 's3_backup_config_v1';
  static const accessKeyIdKey = 's3_backup_access_key_id';
  static const secretAccessKeyKey = 's3_backup_secret_access_key';
  static const sessionTokenKey = 's3_backup_session_token';

  final String? displayName;
  final S3BackupPreset providerPreset;
  final String endpoint;
  final String region;
  final String bucket;
  final String prefix;
  final bool pathStyle;
  final bool allowInsecureHttp;

  const S3BackupConfig({
    this.displayName,
    this.providerPreset = S3BackupPreset.other,
    required this.endpoint,
    required this.region,
    required this.bucket,
    this.prefix = 'UnboundChat Backups',
    this.pathStyle = true,
    this.allowInsecureHttp = false,
  });

  factory S3BackupConfig.cloudflareR2({
    required String accountId,
    required String bucket,
    String? displayName,
    String prefix = 'UnboundChat Backups',
    bool pathStyle = true,
    bool allowInsecureHttp = false,
  }) {
    final normalizedAccountId = accountId.trim();
    return S3BackupConfig(
      displayName: displayName,
      providerPreset: S3BackupPreset.cloudflareR2,
      endpoint: 'https://$normalizedAccountId.r2.cloudflarestorage.com',
      region: 'auto',
      bucket: bucket,
      prefix: prefix,
      pathStyle: pathStyle,
      allowInsecureHttp: allowInsecureHttp,
    );
  }

  factory S3BackupConfig.amazonS3({
    required String region,
    required String bucket,
    String? displayName,
    String prefix = 'UnboundChat Backups',
    bool pathStyle = false,
    bool allowInsecureHttp = false,
  }) {
    final normalizedRegion = region.trim();
    return S3BackupConfig(
      displayName: displayName,
      providerPreset: S3BackupPreset.amazonS3,
      endpoint: 'https://s3.$normalizedRegion.amazonaws.com',
      region: normalizedRegion,
      bucket: bucket,
      prefix: prefix,
      pathStyle: pathStyle,
      allowInsecureHttp: allowInsecureHttp,
    );
  }

  factory S3BackupConfig.backblazeB2({
    required String endpoint,
    required String bucket,
    String? displayName,
    String prefix = 'UnboundChat Backups',
    bool pathStyle = true,
    bool allowInsecureHttp = false,
  }) {
    return S3BackupConfig(
      displayName: displayName,
      providerPreset: S3BackupPreset.backblazeB2,
      endpoint: endpoint,
      region: inferBackblazeB2Region(endpoint),
      bucket: bucket,
      prefix: prefix,
      pathStyle: pathStyle,
      allowInsecureHttp: allowInsecureHttp,
    );
  }

  bool get isComplete =>
      endpoint.trim().isNotEmpty &&
      region.trim().isNotEmpty &&
      bucket.trim().isNotEmpty;

  String get effectiveDisplayName {
    final custom = displayName?.trim();
    if (custom != null && custom.isNotEmpty) return custom;
    final normalizedBucket = bucket.trim();
    if (normalizedBucket.isNotEmpty) return normalizedBucket;
    return 'S3';
  }

  String get normalizedPrefix => prefix
      .trim()
      .replaceAll('\\', '/')
      .split('/')
      .where((part) => part.isNotEmpty)
      .join('/');

  Map<String, dynamic> toJson() => {
    if (displayName?.trim().isNotEmpty == true)
      'display_name': displayName!.trim(),
    'provider_preset': providerPreset.name,
    'endpoint': endpoint.trim(),
    'region': region.trim(),
    'bucket': bucket.trim(),
    'prefix': normalizedPrefix,
    'path_style': pathStyle,
    'allow_insecure_http': allowInsecureHttp,
  };

  factory S3BackupConfig.fromJson(Map<String, dynamic> json) => S3BackupConfig(
    displayName: json['display_name'] as String?,
    providerPreset: _s3BackupPresetFromName(json['provider_preset'] as String?),
    endpoint: json['endpoint'] as String? ?? '',
    region: json['region'] as String? ?? '',
    bucket: json['bucket'] as String? ?? '',
    prefix: json['prefix'] as String? ?? 'UnboundChat Backups',
    pathStyle: json['path_style'] as bool? ?? true,
    allowInsecureHttp: json['allow_insecure_http'] as bool? ?? false,
  );
}

String inferBackblazeB2Region(String endpoint) {
  final raw = endpoint.trim();
  final uri = Uri.tryParse(raw.contains('://') ? raw : 'https://$raw');
  final host = uri?.host.toLowerCase() ?? '';
  final match = RegExp(
    r'^s3\.([a-z0-9-]+)\.backblazeb2\.com$',
  ).firstMatch(host);
  return match?.group(1) ?? '';
}

/// Secret key material used to authenticate S3-compatible backup uploads.
class S3BackupCredentials {
  final String accessKeyId;
  final String secretAccessKey;
  final String? sessionToken;

  const S3BackupCredentials({
    required this.accessKeyId,
    required this.secretAccessKey,
    this.sessionToken,
  });

  bool get isComplete =>
      accessKeyId.trim().isNotEmpty && secretAccessKey.trim().isNotEmpty;
}

/// User-configured SMB/network-share backup destination settings.
class NetworkShareBackupConfig {
  static const prefsKey = 'network_share_backup_config_v1';
  static const usernameKey = 'network_share_backup_username';
  static const passwordKey = 'network_share_backup_password';
  static const domainKey = 'network_share_backup_domain';

  final String? displayName;
  final String host;
  final String share;
  final String remotePath;
  final bool requireSigning;
  final bool requireEncryption;

  const NetworkShareBackupConfig({
    this.displayName,
    required this.host,
    required this.share,
    this.remotePath = 'UnboundChat Backups',
    this.requireSigning = true,
    this.requireEncryption = false,
  });

  bool get isComplete => host.trim().isNotEmpty && share.trim().isNotEmpty;

  String get effectiveDisplayName {
    final custom = displayName?.trim();
    if (custom != null && custom.isNotEmpty) return custom;
    final normalizedHost = host.trim();
    final normalizedShare = share.trim();
    if (normalizedHost.isNotEmpty && normalizedShare.isNotEmpty) {
      return '\\\\$normalizedHost\\$normalizedShare';
    }
    return 'Network Share';
  }

  String get normalizedRemotePath => remotePath
      .trim()
      .replaceAll('\\', '/')
      .split('/')
      .where((part) => part.isNotEmpty)
      .join('/');

  Map<String, dynamic> toJson() => {
    if (displayName?.trim().isNotEmpty == true)
      'display_name': displayName!.trim(),
    'host': host.trim(),
    'share': share.trim(),
    'remote_path': normalizedRemotePath,
    'require_signing': requireSigning,
    'require_encryption': requireEncryption,
  };

  factory NetworkShareBackupConfig.fromJson(Map<String, dynamic> json) =>
      NetworkShareBackupConfig(
        displayName: json['display_name'] as String?,
        host: json['host'] as String? ?? '',
        share: json['share'] as String? ?? '',
        remotePath: json['remote_path'] as String? ?? 'UnboundChat Backups',
        requireSigning: json['require_signing'] as bool? ?? true,
        requireEncryption: json['require_encryption'] as bool? ?? false,
      );
}

/// Holds the host, share, and normalized remote path parsed from a network address.
class NetworkShareAddressParts {
  const NetworkShareAddressParts({
    required this.host,
    required this.share,
    this.remotePath = '',
  });

  final String host;
  final String share;
  final String remotePath;

  bool get isComplete => host.trim().isNotEmpty && share.trim().isNotEmpty;

  String get normalizedRemotePath => remotePath
      .trim()
      .replaceAll('\\', '/')
      .split('/')
      .where((part) => part.isNotEmpty)
      .join('/');
}

NetworkShareAddressParts? parseNetworkShareAddress(String input) {
  final raw = input.trim();
  if (raw.isEmpty) return null;

  if (raw.toLowerCase().startsWith('smb://')) {
    try {
      final uri = Uri.parse(raw);
      if (uri.host.trim().isEmpty) return null;
      // Uri.pathSegments already decodes each component. A second decode can
      // turn a literal percent escape in a filename into a directory separator.
      if (RegExp(r'%(?![0-9a-fA-F]{2})').hasMatch(raw)) {
        throw const FormatException('Malformed SMB percent escape');
      }
      final segments = uri.pathSegments
          .where((part) => part.trim().isNotEmpty)
          .toList();
      if (segments.isEmpty) return null;
      return NetworkShareAddressParts(
        host: uri.host,
        share: segments.first,
        remotePath: segments.skip(1).join('/'),
      );
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.backupNetworkShareConfigFailed,
        fields: {
          'phase': LogValue.token('address_validation'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidFormat),
        },
      );
      return null;
    }
  }

  var normalized = raw.replaceAll('\\', '/');
  while (normalized.startsWith('/')) {
    normalized = normalized.substring(1);
  }
  final parts = normalized
      .split('/')
      .where((part) => part.trim().isNotEmpty)
      .toList();
  if (parts.length < 2) return null;
  return NetworkShareAddressParts(
    host: parts[0],
    share: parts[1],
    remotePath: parts.skip(2).join('/'),
  );
}

/// Optional credentials for authenticating to an SMB/network share.
class NetworkShareCredentials {
  final String? domain;
  final String? username;
  final String? password;

  const NetworkShareCredentials({this.domain, this.username, this.password});
}

/// Information about a backup stored in the cloud
class CloudBackupInfo {
  /// False when the provider supplied no usable date and the UI has a fallback.
  final bool creationTimeKnown;
  final String id;
  final String fileName;
  final DateTime createdAt;
  final int fileSize;
  final CloudProviderType providerType;
  final String? deviceName;
  final String? appVersion;

  const CloudBackupInfo({
    this.creationTimeKnown = true,
    required this.id,
    required this.fileName,
    required this.createdAt,
    required this.fileSize,
    this.providerType = CloudProviderType.googleDrive,
    this.deviceName,
    this.appVersion,
  });

  String get fileSizeFormatted => StorageQuota._formatBytes(fileSize);
}

/// Backup manifest containing metadata
class BackupManifest {
  static const int currentVersion = 5;

  final int version;
  final String appVersion;
  final DateTime createdAt;
  final String? deviceId;
  final String? deviceName;
  final String platform;
  final int schemaVersion;
  final BackupStatistics statistics;
  final BackupEncryptionInfo? encryption; // Null for unencrypted backups
  final Map<String, String> checksums;

  /// SHA-256 promises for files referenced by agent workspace and revision rows.
  final Map<String, String> agentFileHashes;

  /// Deduplicated runtime workspace blobs, authenticated by the backup envelope.
  final Map<String, BackupWorkspaceEntry> workspaceFiles;

  /// Exact portable ciphertext promises; local device paths and keys are absent.
  final List<HermesMediaBackupEntry> hermesMedia;

  /// Whether this archive intentionally contains a settings snapshot.
  ///
  /// Version 1 archives did not record this bit and are interpreted as
  /// settings-inclusive to preserve their historical replace-all behavior.
  final bool settingsIncluded;

  const BackupManifest({
    required this.version,
    required this.appVersion,
    required this.createdAt,
    this.deviceId,
    this.deviceName,
    required this.platform,
    required this.schemaVersion,
    required this.statistics,
    this.encryption,
    required this.checksums,
    this.agentFileHashes = const {},
    this.workspaceFiles = const {},
    this.settingsIncluded = true,
    this.hermesMedia = const [],
  });

  Map<String, dynamic> toJson() => {
    'version': version,
    'app_version': appVersion,
    'created_at': createdAt.toIso8601String(),
    'device_id': deviceId,
    'device_name': deviceName,
    'platform': platform,
    'schema_version': schemaVersion,
    'statistics': statistics.toJson(),
    if (encryption != null) 'encryption': encryption!.toJson(),
    'checksums': checksums,
    if (version >= 4) 'agent_files': agentFileHashes,
    if (version >= 5)
      'workspace_files': workspaceFiles.map(
        (key, value) => MapEntry(key, value.toJson()),
      ),
    'settings_included': settingsIncluded,
    if (version >= 3)
      'hermes_media': hermesMedia.map((entry) => entry.toJson()).toList(),
  };

  factory BackupManifest.fromJson(Map<String, dynamic> json) => BackupManifest(
    version: json['version'] as int,
    appVersion: json['app_version'] as String,
    createdAt: DateTime.parse(json['created_at'] as String),
    deviceId: json['device_id'] as String?,
    deviceName: json['device_name'] as String?,
    platform: json['platform'] as String,
    schemaVersion: json['schema_version'] as int,
    statistics: BackupStatistics.fromJson(
      json['statistics'] as Map<String, dynamic>,
    ),
    encryption: json['encryption'] != null
        ? BackupEncryptionInfo.fromJson(
            json['encryption'] as Map<String, dynamic>,
          )
        : null,
    checksums: Map<String, String>.from(json['checksums'] as Map),
    workspaceFiles: (json['version'] as int) >= 5
        ? BackupWorkspaceEntry.parse(json['workspace_files'])
        : const {},
    agentFileHashes: json['agent_files'] is Map
        ? Map<String, String>.from(json['agent_files'] as Map)
        : const {},
    settingsIncluded: json['settings_included'] as bool? ?? true,
    hermesMedia: HermesMediaBackupEntry.parseManifest(json),
  );
}

/// One authenticated portable file promised by a media-aware backup.
final class HermesMediaBackupEntry {
  const HermesMediaBackupEntry({
    required this.assetId,
    required this.generation,
    required this.path,
    required this.encryptedSize,
    required this.encryptedSha256,
  });
  final String assetId;
  final int generation;
  final String path;
  final int encryptedSize;
  final String encryptedSha256;

  void validate() {
    if (!RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(assetId) ||
        generation < 1 ||
        generation > 9007199254740991 ||
        path != 'hermes_media/$assetId.uhb' ||
        encryptedSize < 161 ||
        encryptedSize > 26217728 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(encryptedSha256)) {
      throw const FormatException('Invalid backup media promise');
    }
  }

  Map<String, dynamic> toJson() => {
    'asset_id': assetId,
    'generation': generation,
    'path': path,
    'encrypted_size': encryptedSize,
    'encrypted_sha256': encryptedSha256,
  };

  static List<HermesMediaBackupEntry> parseManifest(
    Map<String, dynamic> manifest,
  ) {
    final raw = manifest['hermes_media'];
    if ((manifest['version'] as int) < 3) {
      if (raw != null) {
        throw const FormatException('Legacy backup cannot promise media');
      }
      return const [];
    }
    if (raw is! List || raw.length > 8188) {
      throw const FormatException('Invalid backup media inventory');
    }
    final entries = <HermesMediaBackupEntry>[];
    String? previous;
    for (final item in raw) {
      if (item is! Map<String, dynamic> ||
          item.length != 5 ||
          !item.keys.toSet().containsAll({
            'asset_id',
            'generation',
            'path',
            'encrypted_size',
            'encrypted_sha256',
          })) {
        throw const FormatException('Invalid backup media promise shape');
      }
      final entry = HermesMediaBackupEntry(
        assetId: item['asset_id'] as String,
        generation: item['generation'] as int,
        path: item['path'] as String,
        encryptedSize: item['encrypted_size'] as int,
        encryptedSha256: item['encrypted_sha256'] as String,
      );
      entry.validate();
      if (previous != null && previous.compareTo(entry.assetId) >= 0) {
        throw const FormatException(
          'Backup media inventory is not unique and ordered',
        );
      }
      previous = entry.assetId;
      entries.add(entry);
    }
    return List.unmodifiable(entries);
  }
}

/// Statistics about backup contents
class BackupStatistics {
  final int foldersCount;
  final int systemPromptsCount;
  final int conversationsCount;
  final int messagesCount;
  final int attachmentsCount;
  final int attachmentsSizeBytes;
  final int projectFilesCount;
  final int projectFilesSizeBytes;
  final int databaseSizeBytes;
  final int settingsSizeBytes;

  const BackupStatistics({
    required this.foldersCount,
    required this.systemPromptsCount,
    required this.conversationsCount,
    required this.messagesCount,
    required this.attachmentsCount,
    required this.attachmentsSizeBytes,
    this.projectFilesCount = 0,
    this.projectFilesSizeBytes = 0,
    this.databaseSizeBytes = 0,
    this.settingsSizeBytes = 0,
  });

  /// Replaces the archive attachment inventory with installed row totals.
  BackupStatistics withAttachmentInventory({
    required int count,
    required int sizeBytes,
  }) => BackupStatistics(
    foldersCount: foldersCount,
    systemPromptsCount: systemPromptsCount,
    conversationsCount: conversationsCount,
    messagesCount: messagesCount,
    attachmentsCount: count,
    attachmentsSizeBytes: sizeBytes,
    projectFilesCount: projectFilesCount,
    projectFilesSizeBytes: projectFilesSizeBytes,
    databaseSizeBytes: databaseSizeBytes,
    settingsSizeBytes: settingsSizeBytes,
  );

  /// Total estimated backup size (database + attachments + settings + overhead)
  int get totalEstimatedBytes {
    // Add ~20% overhead for archive format, encryption, and metadata
    final base =
        databaseSizeBytes +
        attachmentsSizeBytes +
        projectFilesSizeBytes +
        settingsSizeBytes;
    return (base * 1.2).round();
  }

  String get totalSizeFormatted =>
      StorageQuota._formatBytes(totalEstimatedBytes);

  String get attachmentsSizeFormatted =>
      StorageQuota._formatBytes(attachmentsSizeBytes);

  String get projectFilesSizeFormatted =>
      StorageQuota._formatBytes(projectFilesSizeBytes);

  Map<String, dynamic> toJson() => {
    'folders_count': foldersCount,
    'system_prompts_count': systemPromptsCount,
    'conversations_count': conversationsCount,
    'messages_count': messagesCount,
    'attachments_count': attachmentsCount,
    'attachments_size_bytes': attachmentsSizeBytes,
    'project_files_count': projectFilesCount,
    'project_files_size_bytes': projectFilesSizeBytes,
    'database_size_bytes': databaseSizeBytes,
    'settings_size_bytes': settingsSizeBytes,
  };

  factory BackupStatistics.fromJson(Map<String, dynamic> json) =>
      BackupStatistics(
        foldersCount: json['folders_count'] as int,
        systemPromptsCount: json['system_prompts_count'] as int,
        conversationsCount: json['conversations_count'] as int,
        messagesCount: json['messages_count'] as int,
        attachmentsCount: json['attachments_count'] as int,
        attachmentsSizeBytes: json['attachments_size_bytes'] as int,
        projectFilesCount: json['project_files_count'] as int? ?? 0,
        projectFilesSizeBytes: json['project_files_size_bytes'] as int? ?? 0,
        databaseSizeBytes: json['database_size_bytes'] as int? ?? 0,
        settingsSizeBytes: json['settings_size_bytes'] as int? ?? 0,
      );
}

/// Encryption metadata stored in a backup manifest.
class BackupEncryptionInfo {
  final String algorithm;
  final String kdf;
  final int kdfIterations;
  final String salt; // Base64 encoded
  final int? kdfMemoryKiB;
  final int? kdfParallelism;
  final String? kdfPrehash;
  final int? kdfPrehashIterations;
  final int? kdfVersion;
  final int? keyLength;

  const BackupEncryptionInfo({
    required this.algorithm,
    required this.kdf,
    required this.kdfIterations,
    required this.salt,
    this.kdfMemoryKiB,
    this.kdfParallelism,
    this.kdfPrehash,
    this.kdfPrehashIterations,
    this.kdfVersion,
    this.keyLength,
  });

  Map<String, dynamic> toJson() => {
    'algorithm': algorithm,
    'kdf': kdf,
    'kdf_iterations': kdfIterations,
    'salt': salt,
    if (kdfMemoryKiB != null) 'kdf_memory_kib': kdfMemoryKiB,
    if (kdfParallelism != null) 'kdf_parallelism': kdfParallelism,
    if (kdfPrehash != null) 'kdf_prehash': kdfPrehash,
    if (kdfPrehashIterations != null)
      'kdf_prehash_iterations': kdfPrehashIterations,
    if (kdfVersion != null) 'kdf_version': kdfVersion,
    if (keyLength != null) 'key_length': keyLength,
  };

  factory BackupEncryptionInfo.fromJson(Map<String, dynamic> json) =>
      BackupEncryptionInfo(
        algorithm: json['algorithm'] as String,
        kdf: json['kdf'] as String,
        kdfIterations: json['kdf_iterations'] as int,
        salt: json['salt'] as String,
        kdfMemoryKiB: json['kdf_memory_kib'] as int?,
        kdfParallelism: json['kdf_parallelism'] as int?,
        kdfPrehash: json['kdf_prehash'] as String?,
        kdfPrehashIterations: json['kdf_prehash_iterations'] as int?,
        kdfVersion: json['kdf_version'] as int?,
        keyLength: json['key_length'] as int?,
      );
}

/// Progress callback for backup/restore operations
typedef BackupProgressCallback = void Function(BackupProgress progress);

/// Cancellation state shared by the restore UI and restore saga.
class RestoreCancellationToken {
  bool _isCancellable = true;
  final Completer<void> _cancellationRequested = Completer<void>();

  bool get isCancellationRequested => _cancellationRequested.isCompleted;
  bool get isCancellable => _isCancellable;
  Future<void> get whenCancellationRequested => _cancellationRequested.future;

  void cancel() {
    if (_isCancellable && !isCancellationRequested) {
      _cancellationRequested.complete();
    }
  }

  /// Atomically closes cancellation at the database replacement boundary.
  ///
  /// Returns false when cancellation won the race and replacement must not
  /// begin.
  bool markPointOfNoReturn() {
    if (isCancellationRequested) return false;
    _isCancellable = false;
    return true;
  }
}

/// Cancellation state shared by the backup UI and backup creation saga.
///
/// Unlike restore cancellation, dispatching an upload does not close
/// cancellation. It changes the certainty of the result: cancellation before
/// dispatch is clean, while cancellation during an in-flight upload has an
/// unknown remote outcome.
class BackupCancellationToken {
  bool _isCancellationRequested = false;
  bool _wasUploadDispatched = false;
  final Completer<void> _cancellationRequested = Completer<void>();

  bool get isCancellationRequested => _isCancellationRequested;
  bool get isCancellable => !_isCancellationRequested;
  bool get wasUploadDispatched => _wasUploadDispatched;
  Future<void> get whenCancellationRequested => _cancellationRequested.future;

  void cancel() {
    if (_isCancellationRequested) return;
    _isCancellationRequested = true;
    _cancellationRequested.complete();
  }

  /// Atomically marks the point where bytes may be on the wire.
  ///
  /// Returns false when clean cancellation won the race and dispatch must not
  /// begin. Cancellation remains available after this boundary.
  bool markUploadDispatched() {
    if (_isCancellationRequested) return false;
    _wasUploadDispatched = true;
    return true;
  }
}

/// Progress information during backup/restore
class BackupProgress {
  final BackupStage stage;
  final double progress; // 0.0 to 1.0
  final String? currentItem;
  final int? processedItems;
  final int? totalItems;
  final bool cancellable;

  const BackupProgress({
    required this.stage,
    required this.progress,
    this.currentItem,
    this.processedItems,
    this.totalItems,
    this.cancellable = true,
  });

  int get progressPercent => (progress * 100).round();
}

/// Stages of backup/restore process
enum BackupStage {
  preparing,
  exportingDatabase,
  exportingPreferences,
  exportingApiKeys,
  packingAttachments,
  creatingArchive,
  encrypting,
  uploading,
  downloading,
  decrypting,
  extractingArchive,
  restoringDatabase,
  restoringPreferences,
  restoringApiKeys,
  restoringAttachments,
  complete,
  failed,
}

/// Options for creating a backup
class BackupOptions {
  final bool includeConversations;
  final bool includeSystemPrompts;
  final bool includeApiKeys;
  final bool includeSettings;
  final bool includeAttachments;

  const BackupOptions({
    this.includeConversations = true,
    this.includeSystemPrompts = true,
    this.includeApiKeys = true,
    this.includeSettings = true,
    this.includeAttachments = true,
  });

  static const all = BackupOptions();
}

/// Backup target options
enum BackupTarget { local, googleDrive, s3, networkShare }

/// Settings for scheduled backups
class ScheduledBackupSettings {
  final bool enabled;
  final BackupFrequency frequency;
  final int preferredHour; // 0-23
  final int preferredMinute; // 0-59
  final CloudProviderType? cloudProvider;
  final bool wifiOnly;
  final bool requiresCharging;
  final int keepBackupCount;
  final Set<BackupTarget> targets; // Which targets to backup to

  /// Factory and legacy Drive entries apply only while selectable: older apps
  /// also saved the factory suggestion when users changed unrelated settings.
  /// New-format explicit selections remain mandatory after disconnection.
  final bool implicitGoogleDrive;

  const ScheduledBackupSettings({
    this.enabled = false,
    this.frequency = BackupFrequency.weekly,
    this.preferredHour = 2,
    this.preferredMinute = 0,
    this.cloudProvider,
    this.wifiOnly = true,
    this.requiresCharging = false,
    this.keepBackupCount = 5,
    Set<BackupTarget>? targets,
    bool? implicitGoogleDrive,
  }) : targets =
           targets ?? const {BackupTarget.local, BackupTarget.googleDrive},
       implicitGoogleDrive = implicitGoogleDrive ?? (targets == null);

  ScheduledBackupSettings effectiveFor(Set<BackupTarget> selectable) =>
      copyWith(
        targets: {
          for (final target in targets)
            if (target != BackupTarget.googleDrive ||
                !implicitGoogleDrive ||
                selectable.contains(target))
              target,
        },
      );

  ScheduledBackupSettings copyWith({
    bool? enabled,
    BackupFrequency? frequency,
    int? preferredHour,
    int? preferredMinute,
    CloudProviderType? cloudProvider,
    bool? wifiOnly,
    bool? requiresCharging,
    int? keepBackupCount,
    Set<BackupTarget>? targets,
    bool? implicitGoogleDrive,
  }) => ScheduledBackupSettings(
    enabled: enabled ?? this.enabled,
    frequency: frequency ?? this.frequency,
    preferredHour: preferredHour ?? this.preferredHour,
    preferredMinute: preferredMinute ?? this.preferredMinute,
    cloudProvider: cloudProvider ?? this.cloudProvider,
    wifiOnly: wifiOnly ?? this.wifiOnly,
    requiresCharging: requiresCharging ?? this.requiresCharging,
    keepBackupCount: keepBackupCount ?? this.keepBackupCount,
    targets: targets ?? this.targets,
    implicitGoogleDrive: implicitGoogleDrive ?? this.implicitGoogleDrive,
  );

  bool get backupToLocal => targets.contains(BackupTarget.local);
  bool get backupToGoogleDrive => targets.contains(BackupTarget.googleDrive);
  bool get backupToS3 => targets.contains(BackupTarget.s3);
  bool get backupToNetworkShare => targets.contains(BackupTarget.networkShare);
  bool get backupToCloud => backupToGoogleDrive;
  bool get backupToRemote =>
      backupToGoogleDrive || backupToS3 || backupToNetworkShare;

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'frequency': frequency.name,
    'preferred_hour': preferredHour,
    'preferred_minute': preferredMinute,
    'cloud_provider': cloudProvider?.name,
    'wifi_only': wifiOnly,
    'requires_charging': requiresCharging,
    'keep_backup_count': keepBackupCount,
    'targets': targets.map((t) => t.name).toList(),
    'implicit_google_drive': implicitGoogleDrive,
  };

  factory ScheduledBackupSettings.fromJson(Map<String, dynamic> json) =>
      ScheduledBackupSettings(
        enabled: json['enabled'] as bool? ?? false,
        frequency: BackupFrequency.values.firstWhere(
          (f) => f.name == json['frequency'],
          orElse: () => BackupFrequency.weekly,
        ),
        preferredHour: json['preferred_hour'] as int? ?? 2,
        preferredMinute: json['preferred_minute'] as int? ?? 0,
        cloudProvider: json['cloud_provider'] != null
            ? CloudProviderType.values.firstWhere(
                (p) => p.name == json['cloud_provider'],
                orElse: () => CloudProviderType.googleDrive,
              )
            : null,
        wifiOnly: json['wifi_only'] as bool? ?? true,
        requiresCharging: json['requires_charging'] as bool? ?? false,
        keepBackupCount: json['keep_backup_count'] as int? ?? 5,
        implicitGoogleDrive: json['implicit_google_drive'] as bool? ?? true,
        targets:
            (json['targets'] as List<dynamic>?)
                ?.map((t) => _backupTargetFromName(t as String?))
                .toSet() ??
            {BackupTarget.local, BackupTarget.googleDrive},
      );
}

/// Comprehensive last backup information
class LastBackupInfo {
  final DateTime? lastBackupTime;
  final int? lastBackupSizeBytes;
  final String? lastBackupFileName;
  final bool wasSuccessful;

  /// Stable [AppErrorCode] for the last failed backup. Technical detail stays
  /// in structured logs; the UI localizes this code and never renders text
  /// that came from an exception.
  final String? lastErrorCode;
  final Set<BackupTarget> lastTargets;

  const LastBackupInfo({
    this.lastBackupTime,
    this.lastBackupSizeBytes,
    this.lastBackupFileName,
    this.wasSuccessful = true,
    this.lastErrorCode,
    this.lastTargets = const {},
  });

  String get lastBackupSizeFormatted => lastBackupSizeBytes != null
      ? StorageQuota._formatBytes(lastBackupSizeBytes!)
      : 'Unknown';

  bool get hasBackup => lastBackupTime != null;

  Map<String, dynamic> toJson() => {
    'last_backup_time': lastBackupTime?.toIso8601String(),
    'last_backup_size_bytes': lastBackupSizeBytes,
    'last_backup_file_name': lastBackupFileName,
    'was_successful': wasSuccessful,
    'last_error_code': lastErrorCode,
    'last_targets': lastTargets.map((t) => t.name).toList(),
  };

  factory LastBackupInfo.fromJson(Map<String, dynamic> json) => LastBackupInfo(
    lastBackupTime: json['last_backup_time'] != null
        ? DateTime.tryParse(json['last_backup_time'] as String)
        : null,
    lastBackupSizeBytes: json['last_backup_size_bytes'] as int?,
    lastBackupFileName: json['last_backup_file_name'] as String?,
    wasSuccessful: json['was_successful'] as bool? ?? true,
    // Older builds persisted raw exception text under `last_error`; it is
    // deliberately not read back, so such records surface as unclassified.
    lastErrorCode: json['last_error_code'] as String?,
    lastTargets:
        (json['last_targets'] as List<dynamic>?)
            ?.map((t) => _backupTargetFromName(t as String?))
            .toSet() ??
        {},
  );
}

BackupTarget _backupTargetFromName(String? name) {
  if (name == 'cloud') {
    return BackupTarget.googleDrive;
  }
  return BackupTarget.values.firstWhere(
    (target) => target.name == name,
    orElse: () => BackupTarget.local,
  );
}

/// Information about a local backup
class LocalBackupInfo {
  final String filePath;
  final String fileName;
  final DateTime createdAt;
  final int fileSize;
  final BackupManifest? manifest;

  const LocalBackupInfo({
    required this.filePath,
    required this.fileName,
    required this.createdAt,
    required this.fileSize,
    this.manifest,
  });

  String get fileSizeFormatted => StorageQuota._formatBytes(fileSize);
}

/// Result of a backup operation
typedef BackupProviderFailure = ({
  CloudProviderType provider,
  BackupErrorType errorType,
  String message,
});

/// Durable, partition-scoped evidence needed to reconcile an upload whose
/// provider outcome was unknown.
class BackupUploadReconciliationRecord {
  final CloudProviderType provider;
  final String fileName;
  final int expectedSizeBytes;
  final DateTime attemptedAt;

  const BackupUploadReconciliationRecord({
    required this.provider,
    required this.fileName,
    required this.expectedSizeBytes,
    required this.attemptedAt,
  });

  Map<String, dynamic> toJson() => {
    'provider_type': provider.name,
    'file_name': fileName,
    'expected_size_bytes': expectedSizeBytes,
    'attempted_at': attemptedAt.toUtc().toIso8601String(),
  };

  factory BackupUploadReconciliationRecord.fromJson(Map<String, dynamic> json) {
    final providerName = json['provider_type'];
    final fileName = json['file_name'];
    final expectedSizeBytes = json['expected_size_bytes'];
    final attemptedAt = json['attempted_at'];
    if (providerName is! String ||
        fileName is! String ||
        fileName.isEmpty ||
        expectedSizeBytes is! int ||
        expectedSizeBytes < 0 ||
        attemptedAt is! String) {
      throw const FormatException(
        'Invalid backup upload reconciliation record',
      );
    }
    return BackupUploadReconciliationRecord(
      provider: CloudProviderType.values.byName(providerName),
      fileName: fileName,
      expectedSizeBytes: expectedSizeBytes,
      attemptedAt: DateTime.parse(attemptedAt).toUtc(),
    );
  }
}

/// Aggregate outcome returned by backup creation and upload operations.
///
/// Concrete destination evidence and per-provider failures survive even when
/// the overall operation fails.
class BackupResult {
  final bool success;
  final String? filePath;
  final String? cloudFileId;
  final Map<CloudProviderType, String> remoteFileIds;

  /// When these backup contents were produced if that differs from completion.
  final DateTime? backupContentCreatedAt;
  final List<BackupProviderFailure> perProviderFailures;

  /// Source files left out because their bytes disagreed with the database row.
  final List<({int attachmentId, int expectedBytes, int actualBytes})>
  skippedAttachmentIntegrity;
  final BackupManifest? manifest;
  final String? error;
  final BackupErrorType? errorType;

  const BackupResult._({
    required this.success,
    this.filePath,
    this.cloudFileId,
    this.remoteFileIds = const {},
    this.backupContentCreatedAt,
    this.perProviderFailures = const [],
    this.skippedAttachmentIntegrity = const [],
    this.manifest,
    this.error,
    this.errorType,
  });

  factory BackupResult.success({
    String? filePath,
    String? cloudFileId,
    Map<CloudProviderType, String> remoteFileIds = const {},
    DateTime? backupContentCreatedAt,
    List<BackupProviderFailure> perProviderFailures = const [],
    List<({int attachmentId, int expectedBytes, int actualBytes})>
        skippedAttachmentIntegrity =
        const [],
    BackupManifest? manifest,
  }) => BackupResult._(
    success: true,
    filePath: filePath,
    cloudFileId: cloudFileId,
    remoteFileIds: remoteFileIds,
    backupContentCreatedAt: backupContentCreatedAt,
    perProviderFailures: perProviderFailures,
    skippedAttachmentIntegrity: skippedAttachmentIntegrity,
    manifest: manifest,
  );

  factory BackupResult.failure(
    String error,
    BackupErrorType type, {
    String? filePath,
    Map<CloudProviderType, String> remoteFileIds = const {},
    List<BackupProviderFailure> perProviderFailures = const [],
    BackupManifest? manifest,
  }) => BackupResult._(
    success: false,
    filePath: filePath,
    remoteFileIds: remoteFileIds,
    perProviderFailures: perProviderFailures,
    manifest: manifest,
    error: error,
    errorType: type,
  );

  bool get hasUnknownUploadOutcome =>
      errorType == BackupErrorType.cloudUploadOutcomeUnknown ||
      perProviderFailures.any(
        (failure) =>
            failure.errorType == BackupErrorType.cloudUploadOutcomeUnknown,
      );

  /// Destinations proven by concrete local or remote result evidence.
  Set<BackupTarget> get confirmedTargets {
    final targets = <BackupTarget>{
      if (filePath?.isNotEmpty ?? false) BackupTarget.local,
    };
    for (final provider in remoteFileIds.keys) {
      switch (provider) {
        case CloudProviderType.googleDrive:
          targets.add(BackupTarget.googleDrive);
        case CloudProviderType.s3:
          targets.add(BackupTarget.s3);
        case CloudProviderType.networkShare:
          targets.add(BackupTarget.networkShare);
        case CloudProviderType.oneDrive:
        case CloudProviderType.iCloud:
        case CloudProviderType.dropbox:
          break;
      }
    }
    return targets;
  }
}

/// Certainty reached by relisting a provider after an upload outcome is unknown.
sealed class BackupReconcileOutcome {
  const BackupReconcileOutcome();

  const factory BackupReconcileOutcome.landed(String remoteFileId) =
      BackupReconcileLanded;
  const factory BackupReconcileOutcome.confirmedAbsent() =
      BackupReconcileConfirmedAbsent;
  const factory BackupReconcileOutcome.inconclusive(String reason) =
      BackupReconcileInconclusive;
}

/// Confirms that relisting found the uncertain upload and supplies its remote
/// identifier so the existing object can be adopted.
final class BackupReconcileLanded extends BackupReconcileOutcome {
  const BackupReconcileLanded(this.remoteFileId);

  final String remoteFileId;
}

/// Confirms that relisting found no matching object, allowing a new upload to
/// that provider.
final class BackupReconcileConfirmedAbsent extends BackupReconcileOutcome {
  const BackupReconcileConfirmedAbsent();
}

/// Reports that relisting proved neither presence nor absence, so another
/// upload must remain blocked.
final class BackupReconcileInconclusive extends BackupReconcileOutcome {
  const BackupReconcileInconclusive(this.reason);

  final String reason;
}

/// Reasons an attachment row cannot be matched to its v1 archive bytes.
enum RestoreAttachmentOmissionReason { sharedBasename, missingPayload }

/// Bounded, untrusted display text and archive-local identifiers for one row.
final class RestoreAttachmentOmission {
  const RestoreAttachmentOmission({
    required this.attachmentId,
    required this.fileName,
    required this.conversationId,
    required this.conversationTitle,
    required this.reason,
  });

  final int attachmentId;
  final String fileName;
  final int? conversationId;
  final String? conversationTitle;
  final RestoreAttachmentOmissionReason reason;
}

/// Row counts for an accepted partial restore. Suitable for completion state.
final class RestorePartialSummary {
  const RestorePartialSummary({
    required this.restoredAttachmentCount,
    required this.omittedSharedBasenameCount,
    required this.omittedMissingPayloadCount,
  });

  final int restoredAttachmentCount;
  final int omittedSharedBasenameCount;
  final int omittedMissingPayloadCount;

  int get omittedAttachmentCount =>
      omittedSharedBasenameCount + omittedMissingPayloadCount;
}

/// The complete set of omissions that requires consent for this invocation.
final class RestorePartialPreview {
  RestorePartialPreview({
    required this.summary,
    required Iterable<RestoreAttachmentOmission> omissions,
  }) : omissions = List.unmodifiable(omissions);

  final RestorePartialSummary summary;
  final List<RestoreAttachmentOmission> omissions;
}

/// Returns true to approve these omissions, false to decline, or null when
/// the caller can no longer present the decision. Cancel the operation token
/// on disposal if an outstanding prompt cannot return a decision itself.
typedef RestorePartialConfirmation =
    Future<bool?> Function(RestorePartialPreview preview);

/// Result of a restore operation
class RestoreResult {
  final bool success;
  final String? error;

  /// On a committed partial restore this can describe deferred cleanup.
  final BackupErrorType? errorType;
  final BackupStatistics? restoredStats;

  /// Present only when an explicitly approved partial restore committed.
  final RestorePartialSummary? partialSummary;

  bool get isPartial => partialSummary != null;

  const RestoreResult._({
    required this.success,
    this.error,
    this.errorType,
    this.restoredStats,
    this.partialSummary,
  });

  factory RestoreResult.success({BackupStatistics? stats}) =>
      RestoreResult._(success: true, restoredStats: stats);

  factory RestoreResult.partial({
    BackupStatistics? stats,
    required RestorePartialSummary summary,
    BackupErrorType? postInstallErrorType,
  }) => RestoreResult._(
    success: true,
    errorType: postInstallErrorType,
    restoredStats: stats,
    partialSummary: summary,
  );

  factory RestoreResult.failure(String error, BackupErrorType type) =>
      RestoreResult._(success: false, error: error, errorType: type);
}

/// Types of backup errors
enum BackupErrorType {
  encryptionFailed,
  decryptionFailed,
  invalidSecurityKey,
  corruptedBackup,
  sizeLimitExceeded,
  incompatibleVersion,
  checksumMismatch,
  cloudAuthFailed,
  cloudAuthOutcomeUnknown,
  cloudUploadFailed,
  cloudUploadOutcomeUnknown,
  cloudDownloadFailed,
  cloudDownloadOutcomeUnknown,
  remoteDeleteFailed,
  remoteDeleteOutcomeUnknown,
  remoteListFailed,
  remoteListOutcomeUnknown,
  insufficientStorage,
  storageQuotaOutcomeUnknown,
  fileAccessDenied,
  databaseError,
  cancelled,
  unknown,
}

extension BackupErrorTypeCertainty on BackupErrorType {
  // Auth and quota probes mutate no backup, so their uncertainty must not
  // trigger upload-reconciliation aggregation.
  bool get isOutcomeUnknown => switch (this) {
    BackupErrorType.cloudUploadOutcomeUnknown ||
    BackupErrorType.cloudDownloadOutcomeUnknown ||
    BackupErrorType.remoteDeleteOutcomeUnknown ||
    BackupErrorType.remoteListOutcomeUnknown => true,
    _ => false,
  };
}

extension BackupErrorTypeCode on BackupErrorType {
  /// Stable, log- and storage-safe code for this failure class.
  String get errorCode => switch (this) {
    BackupErrorType.encryptionFailed => AppErrorCode.backupEncryptionFailed,
    BackupErrorType.decryptionFailed => AppErrorCode.backupDecryptionFailed,
    BackupErrorType.invalidSecurityKey => AppErrorCode.backupInvalidSecurityKey,
    BackupErrorType.corruptedBackup => AppErrorCode.backupCorrupted,
    BackupErrorType.sizeLimitExceeded => AppErrorCode.backupSizeLimitExceeded,
    BackupErrorType.incompatibleVersion =>
      AppErrorCode.backupIncompatibleVersion,
    BackupErrorType.checksumMismatch => AppErrorCode.backupChecksumMismatch,
    BackupErrorType.cloudAuthFailed =>
      AppErrorCode.backupCloudAuthenticationFailed,
    BackupErrorType.cloudAuthOutcomeUnknown =>
      AppErrorCode.backupCloudAuthenticationOutcomeUnknown,
    BackupErrorType.cloudUploadFailed => AppErrorCode.backupCloudUploadFailed,
    BackupErrorType.cloudUploadOutcomeUnknown =>
      AppErrorCode.backupCloudUploadOutcomeUnknown,
    BackupErrorType.cloudDownloadFailed =>
      AppErrorCode.backupCloudDownloadFailed,
    BackupErrorType.cloudDownloadOutcomeUnknown =>
      AppErrorCode.backupCloudDownloadOutcomeUnknown,
    BackupErrorType.remoteDeleteFailed => AppErrorCode.backupRemoteDeleteFailed,
    BackupErrorType.remoteDeleteOutcomeUnknown =>
      AppErrorCode.backupRemoteDeleteOutcomeUnknown,
    BackupErrorType.remoteListFailed => AppErrorCode.backupRemoteListFailed,
    BackupErrorType.remoteListOutcomeUnknown =>
      AppErrorCode.backupRemoteListOutcomeUnknown,
    BackupErrorType.insufficientStorage =>
      AppErrorCode.backupInsufficientStorage,
    BackupErrorType.storageQuotaOutcomeUnknown =>
      AppErrorCode.backupStorageQuotaOutcomeUnknown,
    BackupErrorType.fileAccessDenied => AppErrorCode.backupFileAccessDenied,
    BackupErrorType.databaseError => AppErrorCode.backupDatabaseError,
    BackupErrorType.cancelled => AppErrorCode.backupCancelled,
    BackupErrorType.unknown => AppErrorCode.backupFailureUnclassified,
  };
}

/// Backup-specific exception
class BackupException with LoggableError implements Exception {
  final String message;
  final BackupErrorType type;
  final Object? originalError;

  const BackupException(this.message, this.type, [this.originalError]);

  @override
  String get errorCode => type.errorCode;

  @override
  Map<String, LogValue> get fields => {'backupErrorType': LogValue.name(type)};

  @override
  String toString() => 'BackupException($type): $message';
}

/// Magic bytes for backup file header
class BackupFileHeader {
  static const List<int> magic = [0x55, 0x42, 0x43, 0x4B]; // "UBCK"
  static const int versionEncrypted = 1;
  static const int versionUnencrypted = 2;
  static const int versionWrappedEncrypted = 3;
  static const int versionChunkedEncrypted = 4;
  static const int version = 4; // Current version
  static const int headerSize = 8; // 4 bytes magic + 4 bytes version

  final int fileVersion;

  const BackupFileHeader({required this.fileVersion});

  bool get isEncrypted =>
      fileVersion == versionEncrypted ||
      fileVersion == versionWrappedEncrypted ||
      fileVersion == versionChunkedEncrypted;

  Uint8List toBytes() {
    final bytes = Uint8List(headerSize);
    bytes.setRange(0, 4, magic);
    bytes[4] = (fileVersion >> 24) & 0xFF;
    bytes[5] = (fileVersion >> 16) & 0xFF;
    bytes[6] = (fileVersion >> 8) & 0xFF;
    bytes[7] = fileVersion & 0xFF;
    return bytes;
  }

  static BackupFileHeader? fromBytes(Uint8List bytes) {
    if (bytes.length < headerSize) return null;

    // Check magic bytes
    for (int i = 0; i < 4; i++) {
      if (bytes[i] != magic[i]) return null;
    }

    final fileVersion =
        (bytes[4] << 24) | (bytes[5] << 16) | (bytes[6] << 8) | bytes[7];

    return BackupFileHeader(fileVersion: fileVersion);
  }

  static bool isValidBackupFile(Uint8List bytes) {
    return fromBytes(bytes) != null;
  }
}
