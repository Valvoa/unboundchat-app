// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, compute, defaultTargetPlatform, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart' as image_picker;
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/errors/exceptions.dart';
import '../../core/utils/native_dialog_scope.dart';
import '../../features/workspace/data/drift_workspace_file_store.dart';
import '../voice/audio_recorder_service.dart';
import '../agent/runtime/tools/audio/audio_metadata.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/app_directories.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../security/app_lock_service.dart';
import 'attachment_capabilities.dart';
import 'image_compression_service.dart';

/// Provider for FilePickerService
final filePickerServiceProvider = Provider<FilePickerService>((ref) {
  return FilePickerService(
    identity: ref.watch(localDataIdentityProvider),
    platformInteractions: ref.watch(appLockServiceProvider.notifier),
  );
});

/// Represents a picked file attachment
class PickedAttachment {
  final String path;
  final String name;
  final int size;
  final String mimeType;
  final AttachmentType type;

  /// Releases a picker-owned copy when the user discards an unsent draft.
  final Future<void> Function()? onDiscard;

  PickedAttachment({
    required this.path,
    required this.name,
    required this.size,
    required this.mimeType,
    required this.type,
    this.onDiscard,
  });

  bool get isImage => type == AttachmentType.image;
  bool get isDocument => type == AttachmentType.document;
  bool get isAudio => type == AttachmentType.audio;

  /// Human-readable file size
  String get formattedSize {
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(1)} KB';
    return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PickedAttachment &&
          runtimeType == other.runtimeType &&
          path == other.path;

  @override
  int get hashCode => path.hashCode;
}

enum AttachmentType { image, document, audio }

/// Why a picked, dropped or pasted file was not turned into an attachment.
enum AttachmentRejectionReason { tooLarge, unsupportedType }

/// A file the user chose that the chat refused, so the UI can name it.
class AttachmentRejection {
  const AttachmentRejection({
    required this.name,
    required this.reason,
    this.maxBytes,
  });

  /// Base name of the refused file.
  final String name;
  final AttachmentRejectionReason reason;

  /// The size limit that refused the file; set for [AttachmentRejectionReason.tooLarge].
  final int? maxBytes;
}

enum ImageSource { camera, gallery }

/// A copied attachment has no bytes or differs from its picked byte count.
class AttachmentIntegrityException with LoggableError implements Exception {
  AttachmentIntegrityException({
    required this.expectedBytes,
    required this.actualBytes,
  });

  final int expectedBytes;
  final int actualBytes;

  @override
  String get errorCode => AppErrorCode.attachmentCopyIntegrityMismatch;

  @override
  Map<String, LogValue> get fields => {
    'expectedBytes': LogValue.count(expectedBytes),
    'actualBytes': LogValue.count(actualBytes),
  };

  @override
  String toString() =>
      'AttachmentIntegrityException: copied byte count differs';
}

/// Cross-platform attachment picker for chat input.
///
/// Wraps two underlying pickers — `image_picker` for camera / gallery,
/// `file_picker` for arbitrary documents — and normalizes the result
/// into a [PickedAttachment]. Images larger than ~5 MB are routed
/// through [ImageCompressionService] before being returned so callers
/// always get a payload that's safe to send to provider APIs.
///
/// Enforces the size ceilings declared as [maxImageSize] / [maxDocSize];
/// pickers throw rather than return when the user selects too large a
/// file so attachment encoding can fail early with a clear error.
class FilePickerService {
  FilePickerService({
    this.identity = const LocalDataIdentity.guest(),
    TrustedPlatformInteractionRunner? platformInteractions,
  }) : _platformInteractions = platformInteractions,
       _compressionService = ImageCompressionService(identity: identity);

  final LocalDataIdentity identity;

  /// Marks the window in which a picker activity owns the screen so app lock
  /// does not read the resulting pause as the user backgrounding the app.
  /// Null in tests and in any caller that builds the service
  /// directly; the picker then simply runs unguarded.
  final TrustedPlatformInteractionRunner? _platformInteractions;

  /// Runs [action] — which must be the platform picker call itself and nothing
  /// more — inside the trusted-interaction window.
  Future<T> _duringPlatformPicker<T>(Future<T> Function() action) {
    final runner = _platformInteractions;
    // The app's own native dialog takes focus; it is not the user leaving.
    return NativeDialogScope.run(
      () => runner == null
          ? action()
          : runner.runTrustedPlatformInteraction(action),
    );
  }

  final image_picker.ImagePicker _imagePicker = image_picker.ImagePicker();
  bool _imagePickerActive = false;
  final ImageCompressionService _compressionService;

  // Maximum file size: 100MB for raw images (will be compressed). Documents
  // and audio use the workspace store's import limit, which every chat
  // attachment must pass on send. Images over 5MB will be compressed.
  static const int maxImageSize = 100 * 1024 * 1024;
  static const int maxDocumentSize = DriftWorkspaceFileStore.maxFileBytes;
  static const int maxProjectFileSize = 50 * 1024 * 1024;
  static const maxAudioDuration = AudioRecorderService.maxDuration;

  /// Desktop clipboard bitmaps can be much larger than the encoded PNG.
  static int get maxBitmapSourceBytes => switch (defaultTargetPlatform) {
    TargetPlatform.windows ||
    TargetPlatform.linux ||
    TargetPlatform.macOS => maxImageSize,
    _ => maxDocumentSize,
  };

  /// Imported files have a separate budget from the one-minute recorder.
  static const maxAttachedAudioDuration = Duration(minutes: 10);

  // Allowed document types — mirrors AttachmentCapabilities.
  static final List<String> allowedDocumentExtensions = AttachmentCapabilities
      .allDocumentExtensions
      .toList();

  // Allowed MIME type prefixes for pickAnyFiles and clipboard.
  // Most text/code/config files resolve to text/* or
  // application/* MIME types, so we allow both prefixes for
  // documents. Image MIME types are allowed separately.
  static const Set<String> _allowedMimePrefixes = {'image/', 'text/', 'audio/'};

  /// Unambiguous audio suffixes. Containers need an audio MIME or track.
  static const audioExtensions = {
    'wav',
    'wave',
    'mp3',
    'm4a',
    'aac',
    'ogg',
    'oga',
    'opus',
    'flac',
    'amr',
    '3ga',
  };

  /// Keep platform audio MIME hints, with audio suffixes as a fallback.
  static AttachmentType classifyAttachment(String path, String mimeType) {
    final mime = mimeType.split(';').first.trim().toLowerCase();
    final extension = p.extension(path).replaceFirst('.', '').toLowerCase();
    if (mime.startsWith('audio/') || audioExtensions.contains(extension)) {
      return AttachmentType.audio;
    }
    return mime.startsWith('image/')
        ? AttachmentType.image
        : AttachmentType.document;
  }

  /// Provider audio format, retaining MIME hints when the file has no suffix.
  static String? audioFormat(String path, String? mimeType) {
    if (classifyAttachment(path, mimeType ?? '') != AttachmentType.audio) {
      return null;
    }
    final extension = path.split('.').last.toLowerCase();
    final fromExtension = switch (extension) {
      'wave' => 'wav',
      'm4a' => 'mp4',
      'oga' || 'opus' => 'ogg',
      '3ga' => '3gp',
      'wav' ||
      'mp3' ||
      'aac' ||
      'ogg' ||
      'flac' ||
      'amr' ||
      '3gp' ||
      'webm' ||
      'mp4' => extension,
      _ => null,
    };
    return fromExtension ??
        switch (mimeType?.split(';').first.toLowerCase()) {
          'audio/wav' || 'audio/x-wav' || 'audio/wave' => 'wav',
          'audio/mpeg' || 'audio/mp3' => 'mp3',
          'audio/mp4' || 'audio/x-m4a' => 'mp4',
          'audio/aac' || 'audio/x-aac' => 'aac',
          'audio/ogg' || 'audio/opus' => 'ogg',
          'audio/flac' || 'audio/x-flac' => 'flac',
          'audio/amr' || 'audio/amr-wb' => 'amr',
          'audio/3gpp' || 'audio/3gpp2' => '3gp',
          'audio/webm' => 'webm',
          _ => null,
        };
  }

  static const Set<String> _allowedMimeTypes = {
    'application/pdf',
    'application/vnd.openxmlformats-officedocument'
        '.wordprocessingml.document',
    'application/json',
    'application/xml',
    'application/javascript',
    'application/x-yaml',
    'application/toml',
    'application/sql',
    'application/x-sh',
    'application/x-httpd-php',
    'application/graphql',
    'application/x-protobuf',
    'application/octet-stream', // many code files fall here
  };

  /// Pick an image from camera or gallery.
  /// Throws [PlatformException] with code 'no_available_camera' if the
  /// device has no camera and [source] is [ImageSource.camera].
  Future<PickedAttachment?> pickImage(ImageSource source) async {
    if (_imagePickerActive) {
      AppLogger.instance.event(
        LogEvents.storageFilePickerTrace,
        fields: {
          'mode': LogValue.token('single_image'),
          'reason': LogValue.token('already_active'),
        },
      );
      return null;
    }

    final image_picker.XFile? xFile;
    _imagePickerActive = true;
    try {
      xFile = await _duringPlatformPicker(
        () => _imagePicker.pickImage(
          source: source == ImageSource.camera
              ? image_picker.ImageSource.camera
              : image_picker.ImageSource.gallery,
          imageQuality: 85,
          maxWidth: 2048,
          maxHeight: 2048,
        ),
      );
      if (xFile == null) return null;
      return await _createAttachment(xFile.path, forceImage: true);
    } on PlatformException catch (e) {
      if (e.code == 'already_active') {
        AppLogger.instance.event(
          LogEvents.storageFilePickerTrace,
          fields: {
            'mode': LogValue.token('single_image'),
            'reason': LogValue.token('native_busy'),
          },
          error: e,
        );
        return null;
      }
      AppLogger.instance.event(
        LogEvents.storageFilePickerDegraded,
        fields: {
          'mode': LogValue.token('single_image'),
          'code': LogValue.token(e.code),
          'source': LogValue.name(source),
        },
        error: e,
        localErrorDetail: true,
      );
      rethrow;
    } finally {
      _imagePickerActive = false;
    }
  }

  /// Pick multiple images from gallery.
  /// Pass [rejections] to collect the files refused for size.
  Future<List<PickedAttachment>> pickMultipleImages({
    List<AttachmentRejection>? rejections,
  }) async {
    if (_imagePickerActive) {
      AppLogger.instance.event(
        LogEvents.storageFilePickerTrace,
        fields: {
          'mode': LogValue.token('multiple_images'),
          'reason': LogValue.token('already_active'),
        },
      );
      return const [];
    }

    final List<image_picker.XFile> xFiles;
    _imagePickerActive = true;
    try {
      xFiles = await _duringPlatformPicker(
        () => _imagePicker.pickMultiImage(
          imageQuality: 85,
          maxWidth: 2048,
          maxHeight: 2048,
        ),
      );
      final attachments = <PickedAttachment>[];
      // Android can return the same resized path twice after overwriting it.
      // Only the last photo at that path is still available.
      final seen = <String>{};
      for (final xFile in xFiles) {
        if (defaultTargetPlatform == TargetPlatform.android &&
            !seen.add(xFile.path)) {
          continue;
        }
        final attachment = await _createAttachment(
          xFile.path,
          forceImage: true,
          rejections: rejections,
        );
        if (attachment != null) {
          attachments.add(attachment);
        }
      }

      return attachments;
    } on PlatformException catch (e) {
      if (e.code == 'already_active') {
        AppLogger.instance.event(
          LogEvents.storageFilePickerTrace,
          fields: {
            'mode': LogValue.token('multiple_images'),
            'reason': LogValue.token('native_busy'),
          },
          error: e,
        );
        return const [];
      }
      AppLogger.instance.event(
        LogEvents.storageFilePickerDegraded,
        fields: {
          'mode': LogValue.token('multiple_images'),
          'code': LogValue.token(e.code),
        },
        error: e,
        localErrorDetail: true,
      );
      rethrow;
    } finally {
      _imagePickerActive = false;
    }
  }

  /// Pick documents (PDF, etc.).
  /// Pass [rejections] to collect the files refused for size.
  Future<List<PickedAttachment>> pickDocuments({
    bool allowMultiple = true,
    List<String>? allowedExtensions,
    List<AttachmentRejection>? rejections,
  }) async {
    final result = await _duringPlatformPicker(
      () => FilePicker.pickFiles(
        allowMultiple: allowMultiple,
        type: FileType.custom,
        allowedExtensions: {
          ...(allowedExtensions ?? allowedDocumentExtensions),
          ...audioExtensions,
          'webm',
          '3gp',
          'mp4',
        }.toList(),
      ),
    );

    if (result == null) return [];

    final attachments = <PickedAttachment>[];
    for (final file in result.files) {
      if (file.path != null) {
        final attachment = await _createAttachment(
          file.path!,
          rejections: rejections,
        );
        if (attachment != null) {
          attachments.add(attachment);
        }
      }
    }

    return attachments;
  }

  /// Pick any files (images or documents).
  /// Files with unsupported MIME types are silently skipped.
  /// Pass [rejectedFiles] to collect paths of rejected files.
  /// Pass [rejections] to collect the files refused for type or size.
  Future<List<PickedAttachment>> pickAnyFiles({
    bool forWorkspace = false,
    bool allowMultiple = true,
    List<String>? rejectedFiles,
    List<AttachmentRejection>? rejections,
  }) async {
    final result = await _duringPlatformPicker(
      () => FilePicker.pickFiles(
        allowMultiple: allowMultiple,
        type: FileType.any,
      ),
    );

    if (result == null) return [];
    rejectedFiles ??= [];

    final attachments = <PickedAttachment>[];
    for (final file in result.files) {
      if (file.path != null) {
        final attachment = await _createAttachment(
          file.path!,
          validateType: true,
          workspace: forWorkspace,
          rejectedFiles: rejectedFiles,
          rejections: rejections,
        );
        if (attachment != null) {
          attachments.add(attachment);
        }
      }
    }

    return attachments;
  }

  /// Pick arbitrary files for a project vault.
  ///
  /// Unlike chat attachments, project vault files are not sent directly to a
  /// model and are not compressed or MIME-filtered. The repository copies
  /// accepted files into app-owned storage before agents can use them.
  /// Hermes can admit larger source files before converting a bitmap and
  /// enforcing its own limit on the stored bytes.
  Future<List<PickedAttachment>> pickProjectFiles({
    int maxSourceBytes = maxProjectFileSize,
    bool allowMultiple = true,
    List<String>? rejectedFiles,
  }) async {
    final result = await _duringPlatformPicker(
      () => FilePicker.pickFiles(
        allowMultiple: allowMultiple,
        type: FileType.any,
      ),
    );

    if (result == null) return [];
    rejectedFiles ??= [];

    final attachments = <PickedAttachment>[];
    for (final file in result.files) {
      final path = file.path;
      if (path == null) continue;
      final attachment = await _createAttachment(
        path,
        projectSourceLimit: maxSourceBytes,
      );
      if (attachment == null) {
        rejectedFiles.add(path);
      } else {
        attachments.add(attachment);
      }
    }

    return attachments;
  }

  /// Read one byte past the limit so a growing source is refused, not truncated.
  static Future<Uint8List> readAudioBytes(String path) async {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in File(path).openRead(0, maxDocumentSize + 1)) {
      buffer.add(chunk);
    }
    return buffer.takeBytes();
  }

  /// Offline metadata reads avoid plug-ins that cache plaintext audio to disk.
  /// Unknown timing fails closed rather than bypassing the voice-note limit.
  static Future<Duration?> audioDuration(
    Uint8List bytes,
    String mimeType,
  ) async {
    return wavDuration(bytes) ??
        AudioMetadata.duration(bytes, audioFormat('audio', mimeType) ?? '');
  }

  /// RIFF chunk lengths work for PCM, float WAV and files with extra metadata.
  static Duration? wavDuration(List<int> bytes) {
    bool tag(int at, String text) {
      if (at + text.length > bytes.length) return false;
      for (var i = 0; i < text.length; i++) {
        if (bytes[at + i] != text.codeUnitAt(i)) return false;
      }
      return true;
    }

    int uint32(int at) =>
        bytes[at] |
        bytes[at + 1] << 8 |
        bytes[at + 2] << 16 |
        bytes[at + 3] << 24;
    if (bytes.length < 12 || !tag(0, 'RIFF') || !tag(8, 'WAVE')) return null;
    final end = uint32(4) + 8;
    if (end > bytes.length || end < 12) return null;
    var byteRate = 0;
    var samplesSize = 0;
    for (var at = 12; at + 8 <= end;) {
      final length = uint32(at + 4);
      final start = at + 8;
      if (length > end - start) return null;
      if (tag(at, 'fmt ') && length >= 16) {
        final encoding = bytes[start] | bytes[start + 1] << 8;
        if (encoding != 1 && encoding != 3) return null;
        final sampleRate = uint32(start + 4);
        final channels = bytes[start + 2] | bytes[start + 3] << 8;
        final blockAlign = bytes[start + 12] | bytes[start + 13] << 8;
        final bits = bytes[start + 14] | bytes[start + 15] << 8;
        if (sampleRate == 0 ||
            channels == 0 ||
            bits == 0 ||
            bits % 8 != 0 ||
            blockAlign != channels * bits ~/ 8) {
          return null;
        }
        // Derive timing from the sample layout, not a caller-supplied byte rate.
        byteRate = sampleRate * blockAlign;
      } else if (tag(at, 'data')) {
        samplesSize += length;
      }
      at = start + length + (length.isOdd ? 1 : 0);
    }
    return byteRate > 0 && samplesSize > 0
        ? Duration(microseconds: samplesSize * 1000000 ~/ byteRate)
        : null;
  }

  /// Check if a MIME type is allowed for attachment.
  bool _isAllowedMimeType(String mimeType, {String? filePath}) {
    final lower = mimeType.toLowerCase();
    if (_allowedMimeTypes.contains(lower)) return true;
    for (final prefix in _allowedMimePrefixes) {
      if (lower.startsWith(prefix)) return true;
    }
    // Fall back to extension check — many code/config files
    // resolve to application/octet-stream or other generic
    // MIME types that wouldn't match above.
    if (filePath != null) {
      final ext = p.extension(filePath).replaceAll('.', '').toLowerCase();
      if (audioExtensions.contains(ext) ||
          {'webm', 'mp4', '3gp'}.contains(ext) ||
          AttachmentCapabilities.allDocumentExtensions.contains(ext)) {
        return true;
      }
    }
    return false;
  }

  static AttachmentRejection _unsupportedType(String path) =>
      AttachmentRejection(
        name: p.basename(path),
        reason: AttachmentRejectionReason.unsupportedType,
      );

  Future<PickedAttachment?> _createAttachment(
    String path, {
    int? projectSourceLimit,
    bool forceImage = false,
    bool validateType = false,
    bool workspace = false,
    List<String>? rejectedFiles,
    String? suppliedMimeType,
    List<AttachmentRejection>? rejections,
  }) async {
    final file = File(path);
    if (!await file.exists()) return null;

    final stat = await file.stat();
    final size = stat.size;
    var name = p.basename(path);
    var mimeType =
        suppliedMimeType ?? lookupMimeType(path) ?? 'application/octet-stream';

    if (projectSourceLimit == null) {
      final image = !workspace
          ? await imageFileMetadata(path, name, mimeType)
          : (name: name, mimeType: mimeType, bitmap: false);
      name = image.name;
      mimeType = image.mimeType;
      // An extension alone cannot authorize decoding or sending a bitmap.
      if ((!workspace && mimeType == 'image/bmp' && !image.bitmap) ||
          (validateType && !_isAllowedMimeType(mimeType, filePath: path))) {
        AppLogger.instance.event(
          LogEvents.storageFileValidationBlocked,
          fields: {'reason': LogValue.token('unsupported_type')},
        );
        rejectedFiles?.add(path);
        rejections?.add(_unsupportedType(path));
        return null;
      }
    }
    var type = forceImage || mimeType.startsWith('image/')
        ? AttachmentType.image
        : classifyAttachment(path, mimeType);

    if (type == AttachmentType.document &&
        {
          'webm',
          '3gp',
          'mp4',
        }.contains(p.extension(path).replaceFirst('.', '').toLowerCase()) &&
        size <= maxDocumentSize &&
        await _audioOnlyContainer(file)) {
      type = AttachmentType.audio;
      mimeType = switch (p.extension(path).toLowerCase()) {
        '.webm' => 'audio/webm',
        '.3gp' => 'audio/3gpp',
        _ => 'audio/mp4',
      };
    }

    if (type == AttachmentType.audio &&
        !mimeType.toLowerCase().startsWith('audio/')) {
      final format = audioFormat(path, mimeType);
      if (format != null) {
        mimeType = format == '3gp' ? 'audio/3gpp' : 'audio/$format';
      }
    }

    // Validate file size
    final maxSize =
        projectSourceLimit ??
        switch (type) {
          AttachmentType.image when !workspace && mimeType == 'image/bmp' =>
            maxBitmapSourceBytes,
          AttachmentType.image => maxImageSize,
          _ => maxDocumentSize,
        };
    if (size > maxSize &&
        (type != AttachmentType.audio || projectSourceLimit != null)) {
      _logSizeLimit(size, maxSize, type);
      rejections?.add(
        AttachmentRejection(
          name: name,
          reason: AttachmentRejectionReason.tooLarge,
          maxBytes: maxSize,
        ),
      );
      return null;
    }

    if (!workspace && projectSourceLimit == null && mimeType == 'image/bmp') {
      final converted = await _convertBitmap(path, name);
      if (converted == null) {
        rejectedFiles?.add(path);
        rejections?.add(_unsupportedType(path));
      }
      return converted;
    }

    final attachment = PickedAttachment(
      path: path,
      name: name,
      size: size,
      mimeType: mimeType,
      type: type,
    );
    if (projectSourceLimit == null &&
        attachment.isImage &&
        _compressionService.needsCompression(size)) {
      final compressed = await _compressImage(attachment, workspace: workspace);
      if (compressed.path != path) return compressed;
    }
    if (forceImage &&
        defaultTargetPlatform == TargetPlatform.android &&
        p.basename(path).startsWith('scaled_')) {
      final copy = await _preserveAndroidPhoto(file, name);
      if (copy == null) return attachment;
      // Only this newly created account-cache file belongs to the draft.
      return PickedAttachment(
        path: copy.path,
        name: name,
        size: size,
        mimeType: mimeType,
        type: type,
        onDiscard: () async {
          await copy.delete();
        },
      );
    }
    return attachment;
  }

  // image_picker_android reuses cache/scaled_<basename> across picks.
  // Keep the display name but give the draft its own file before the next pick.
  Future<File?> _preserveAndroidPhoto(File file, String name) async {
    try {
      final cache = await AppDirectories.getCacheDirectory(identity: identity);
      final targetPath = p.join(
        cache.path,
        '${const Uuid().v4()}${p.extension(name)}',
      );
      return await file.copy(targetPath);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.storageFilePickerDegraded,
        fields: {
          'reason': LogValue.token('photo_copy'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      return null;
    }
  }

  void _logSizeLimit(int size, int maxSize, AttachmentType type) {
    AppLogger.instance.event(
      LogEvents.storageFileValidationBlocked,
      fields: {
        'reason': LogValue.token('size_limit'),
        'byteCount': LogValue.count(size),
        'maxBytes': LogValue.count(maxSize),
        'fileType': LogValue.name(type),
      },
    );
  }

  // The decoder, worker and cache can all fail. Keep the refusal local
  // to this file so a later picture in the same selection can still arrive.
  Future<PickedAttachment?> _convertBitmap(String path, String name) async {
    try {
      final png = await bitmapFileToPng(path);
      final converted = await createFromBytes(
        bytes: png,
        mimeType: 'image/png',
      );
      if (converted == null) return null;
      return PickedAttachment(
        path: converted.path,
        name: p.setExtension(name, p.extension(converted.name)),
        size: converted.size,
        mimeType: converted.mimeType,
        type: AttachmentType.image,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.storageFileValidationBlocked,
        fields: {
          'reason': LogValue.token('bitmap_conversion'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      return null;
    }
  }

  Future<PickedAttachment> _compressImage(
    PickedAttachment original, {
    required bool workspace,
  }) async {
    AppLogger.instance.event(
      LogEvents.storageImageCompressionTrace,
      fields: {'phase': LogValue.token('picker_start')},
    );
    try {
      final result = await _compressionService.compressIfNeeded(original.path);
      if (!result.wasCompressed) return original;
      final name = p.basename(result.path);
      final mime = lookupMimeType(result.path) ?? original.mimeType;
      final image = !workspace
          ? await imageFileMetadata(result.path, name, mime)
          : (name: name, mimeType: mime, bitmap: false);
      AppLogger.instance.event(
        LogEvents.storageImageCompressionTrace,
        fields: {
          'phase': LogValue.token('picker_complete'),
          'savings': LogValue.token(result.savingsPercent),
        },
      );
      return PickedAttachment(
        path: result.path,
        name: image.name,
        size: result.compressedSize,
        mimeType: image.mimeType,
        type: AttachmentType.image,
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.storageImageCompressionDegraded,
        fields: {'fallback': LogValue.token('original')},
        error: e,
        localErrorDetail: true,
      );
      return original;
    }
  }

  /// Picker paths and clipboard labels can still describe the source format
  /// after a platform conversion. Read just the final file signature.
  static Future<({String name, String mimeType, bool bitmap})>
  imageFileMetadata(String path, String name, String mimeType) async {
    try {
      final header = await File(path)
          .openRead(0, _headerLimit)
          .fold<List<int>>(<int>[], (buffer, chunk) => buffer..addAll(chunk));
      final image = imageMetadata(header, name, mimeType);
      return (
        name: image.name,
        mimeType: image.mimeType,
        bitmap: isBitmap(header),
      );
    } on FileSystemException catch (error) {
      AppLogger.instance.event(
        LogEvents.storageFilePickerDegraded,
        fields: {
          'mode': LogValue.token('image_header'),
          'reason': LogValue.token('unreadable_image_header'),
          'fallback': LogValue.token('original_metadata'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      return (name: name, mimeType: mimeType, bitmap: false);
    }
  }

  // Include compatible brands in the ISO BMFF file type box.
  static const _headerLimit = 256;

  static bool _isAvif(List<int> bytes) {
    if (bytes.length < 12 || String.fromCharCodes(bytes, 4, 8) != 'ftyp') {
      return false;
    }
    final size =
        (bytes[0] << 24) | (bytes[1] << 16) | (bytes[2] << 8) | bytes[3];
    for (
      var i = 8;
      i + 4 <= size && i + 4 <= bytes.length && i < _headerLimit;
      i += 4
    ) {
      if (i == 12) continue; // minor version
      final brand = String.fromCharCodes(bytes, i, i + 4);
      if (brand == 'avif' || brand == 'avis') return true;
    }
    return false;
  }

  static ({String name, String mimeType}) imageMetadata(
    List<int> bytes,
    String name,
    String mimeType,
  ) {
    final detected = isBitmap(bytes)
        ? 'image/bmp'
        : _isAvif(bytes)
        ? 'image/avif'
        : lookupMimeType('', headerBytes: bytes);
    if (detected == 'image/heif' && lookupMimeType(name) == 'image/avif') {
      // mif1 alone identifies a family, not the codec.
      return (name: name, mimeType: 'image/avif');
    }
    if (detected == null || !detected.startsWith('image/')) {
      if (!mimeType.startsWith('image/')) {
        return (name: name, mimeType: mimeType);
      }
      AppLogger.instance.event(
        LogEvents.storageFilePickerDegraded,
        fields: {
          'mode': LogValue.token('image_header'),
          'reason': LogValue.token('unknown_image_header'),
          'fallback': LogValue.token('original_metadata'),
        },
      );
      return (name: name, mimeType: mimeType);
    }
    final extension = extensionFromMime(detected);
    if (extension != null && lookupMimeType(name) != detected) {
      name = p.setExtension(name, '.$extension');
    }
    return (name: name, mimeType: detected);
  }

  static bool isBitmap(List<int> bytes) =>
      bytes.length >= 18 &&
      bytes[0] == 0x42 &&
      bytes[1] == 0x4d &&
      // A Windows bitmap has a little-endian DIB header size after BM.
      bytes[14] >= 12 &&
      bytes[14] <= 124 &&
      bytes[15] == 0 &&
      bytes[16] == 0 &&
      bytes[17] == 0;

  static Future<Uint8List> bitmapFileToPng(String path) async {
    final limit = maxBitmapSourceBytes;
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in File(path).openRead(0, limit + 1)) {
      buffer.add(chunk);
    }
    return bitmapToPng(buffer.takeBytes());
  }

  static Future<Uint8List> bitmapToPng(Uint8List bytes) {
    if (bytes.length > maxBitmapSourceBytes) {
      throw ImageCompressionException('Bitmap exceeds the attachment limit');
    }
    return compute(_encodeBitmap, bytes);
  }

  /// An uncompressed 24-bit BMP uses at least three bytes per pixel, so
  /// every such file within the source limit also fits this pixel limit.
  @visibleForTesting
  static bool bitmapDimensionsAllowed(int width, int height) =>
      width > 0 && height > 0 && width * height <= maxImageSize ~/ 3;

  static Uint8List _encodeBitmap(Uint8List bytes) {
    final decoder = img.BmpDecoder();
    final info = decoder.startDecode(bytes);
    // Bound the expanded pixel buffer as well as the encoded input.
    if (info == null || !bitmapDimensionsAllowed(info.width, info.height)) {
      throw ImageCompressionException('Invalid or oversized bitmap');
    }
    // image 4.8 reads fixed-stride rows even for RLE. Its compression
    // indices match the BMP header codes BI_RGB (0) and BI_BITFIELDS (3).
    if (info.compression.index != 0 && info.compression.index != 3) {
      throw ImageCompressionException('Unsupported bitmap compression');
    }
    return img.encodePng(decoder.decodeFrame(0));
  }

  /// Only track metadata can distinguish audio WebM/3GP from video containers.
  /// Walk box boundaries, never arbitrary codec strings in the media payload.
  Future<bool> _audioOnlyContainer(File file) async {
    var bytes = await file
        .openRead(0, 256 * 1024)
        .fold<List<int>>(<int>[], (buffer, chunk) => buffer..addAll(chunk));
    var audioTrack = false;
    var videoTrack = false;
    void ebml(int start, int end, int depth) {
      if (depth > 6) return;
      var at = start;
      while (at < end) {
        int? readVint({required bool id}) {
          if (at >= end || bytes[at] == 0) return null;
          var mask = 0x80;
          var length = 1;
          while (bytes[at] & mask == 0) {
            mask >>= 1;
            length++;
          }
          if (length > (id ? 4 : 8) || at + length > end) return null;
          var value = id ? bytes[at] : bytes[at] & (mask - 1);
          at++;
          for (var index = 1; index < length; index++) {
            value = value * 256 + bytes[at++];
          }
          if (!id && value == (1 << (7 * length)) - 1) return end - at;
          return value;
        }

        final id = readVint(id: true);
        final size = readVint(id: false);
        if (id == null || size == null) return;
        final stop = (at + size).clamp(at, end);
        if ({0x18538067, 0x1654ae6b, 0xae}.contains(id)) {
          ebml(at, stop, depth + 1);
        } else if (id == 0x83 && size == 1 && at < stop) {
          audioTrack = audioTrack || bytes[at] == 2;
          videoTrack = videoTrack || bytes[at] == 1;
        }
        at = stop;
      }
    }

    int uint32(int at) =>
        bytes[at] * 16777216 +
        bytes[at + 1] * 65536 +
        bytes[at + 2] * 256 +
        bytes[at + 3];
    void boxes(int start, int end, int depth) {
      if (depth > 6) return;
      for (var at = start; at + 8 <= end;) {
        final size = uint32(at);
        if (size < 8 || size > end - at) return;
        final tag = String.fromCharCodes(bytes.sublist(at + 4, at + 8));
        if ({'moov', 'trak', 'mdia'}.contains(tag)) {
          boxes(at + 8, at + size, depth + 1);
        } else if (tag == 'hdlr' && size >= 20) {
          final handler = String.fromCharCodes(bytes.sublist(at + 16, at + 20));
          audioTrack = audioTrack || handler == 'soun';
          videoTrack = videoTrack || handler == 'vide';
        }
        at += size;
      }
    }

    if (p.extension(file.path).toLowerCase() == '.webm') {
      ebml(0, bytes.length, 0);
    } else {
      // Phone containers can put moov after the media data. Seek over payloads
      // and read only the bounded metadata box, rather than loading the file.
      final reader = await file.open();
      try {
        final total = await reader.length();
        var offset = 0;
        for (var count = 0; offset + 8 <= total && count < 256; count++) {
          await reader.setPosition(offset);
          final header = await reader.read(8);
          if (header.length != 8) return false;
          final size =
              header[0] * 16777216 +
              header[1] * 65536 +
              header[2] * 256 +
              header[3];
          if (size < 8 || size > total - offset) return false;
          if (String.fromCharCodes(header.sublist(4, 8)) == 'moov') {
            if (size > 1024 * 1024) return false;
            bytes = [...header, ...await reader.read(size - 8)];
            if (bytes.length != size) return false;
            boxes(0, bytes.length, 0);
            break;
          }
          offset += size;
        }
      } finally {
        await reader.close();
      }
    }
    return audioTrack && !videoTrack;
  }

  /// Validate file size and return error message if invalid
  String? validateFileSize(PickedAttachment attachment) {
    final maxSize = attachment.isImage ? maxImageSize : maxDocumentSize;
    if (attachment.size > maxSize) {
      final maxMB = maxSize / (1024 * 1024);
      return 'File exceeds ${maxMB.toStringAsFixed(0)}MB limit';
    }
    return null;
  }

  /// Validate attachment and return error message if invalid.
  /// Checks both size and MIME type.
  String? validateAttachment(PickedAttachment attachment) {
    if (!_isAllowedMimeType(attachment.mimeType, filePath: attachment.path)) {
      return 'Unsupported file type: ${attachment.mimeType}';
    }
    return validateFileSize(attachment);
  }

  /// Copy attachment to permanent app storage
  /// Returns the new path in the app's data directory
  Future<String> copyToAppStorage(
    PickedAttachment attachment,
    int messageId, {
    String? copyOperationId,
  }) async {
    final baseDir = await AppDirectories.getAttachmentsDirectory(
      identity: identity,
    );
    final attachmentsDir = _attachmentCopyDirectory(
      baseDir,
      messageId,
      copyOperationId,
    );

    // Create directory if it doesn't exist
    if (!await attachmentsDir.exists()) {
      await attachmentsDir.create(recursive: true);
    }

    // Generate unique filename to avoid conflicts
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final extension = p.extension(attachment.name);
    final rawBaseName = p.basenameWithoutExtension(attachment.name);
    final baseName = rawBaseName
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')
        .replaceAll(RegExp(r'^\.+$'), 'attachment');
    final newFileName =
        '${baseName.isEmpty ? 'attachment' : baseName}_'
        '$timestamp$extension';
    final newPath = p.join(attachmentsDir.path, newFileName);

    // Copy file to permanent location
    final sourceFile = File(attachment.path);
    final copiedFile = await sourceFile.copy(newPath);
    final copiedBytes = await copiedFile.length();
    // A size of 0 means "not measured yet" (the voice-send path fills it in
    // later); an empty copy is never a usable attachment.
    if (copiedBytes == 0 ||
        (attachment.size > 0 && copiedBytes != attachment.size)) {
      await copiedFile.delete();
      throw AttachmentIntegrityException(
        expectedBytes: attachment.size,
        actualBytes: copiedBytes,
      );
    }

    return newPath;
  }

  /// Delete all attachments for a message
  Future<void> deleteMessageAttachments(
    int messageId, {
    String? copyOperationId,
  }) async {
    final baseDir = await AppDirectories.getAttachmentsDirectory(
      identity: identity,
    );
    final attachmentsDir = _attachmentCopyDirectory(
      baseDir,
      messageId,
      copyOperationId,
    );

    if (await attachmentsDir.exists()) {
      await attachmentsDir.delete(recursive: true);
    }
  }

  /// Delete all attachments (for clearing app data)
  Future<void> deleteAllAttachments() async {
    final attachmentsDir = await AppDirectories.getAttachmentsDirectory(
      identity: identity,
    );

    if (await attachmentsDir.exists()) {
      await attachmentsDir.delete(recursive: true);
    }
  }

  /// Copy audio file to permanent app storage
  /// Returns the new path in the app's data directory
  Future<String> copyAudioToAppStorage(
    String sourcePath,
    int messageId, {
    String? copyOperationId,
  }) async {
    final baseDir = await AppDirectories.getAttachmentsDirectory(
      identity: identity,
    );
    final attachmentsDir = _attachmentCopyDirectory(
      baseDir,
      messageId,
      copyOperationId,
    );

    // Create directory if it doesn't exist
    if (!await attachmentsDir.exists()) {
      await attachmentsDir.create(recursive: true);
    }

    // Generate unique filename
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final extension = p.extension(sourcePath);
    final newFileName = 'voice_$timestamp$extension';
    final newPath = '${attachmentsDir.path}/$newFileName';

    // Copy file to permanent location
    final sourceFile = File(sourcePath);
    await sourceFile.copy(newPath);

    return newPath;
  }

  /// Create attachment from a file path (e.g., from clipboard file paste).
  /// Returns null if the file is missing, too large or of an unsupported type.
  /// Pass [rejections] to collect a refusal for type or size.
  Future<PickedAttachment?> createFromFilePath(
    String path, {
    String? mimeType,
    List<AttachmentRejection>? rejections,
  }) async {
    return _createAttachment(
      path,
      validateType: true,
      suppliedMimeType: mimeType,
      rejections: rejections,
    );
  }

  /// Create attachment from raw bytes (e.g., from clipboard)
  /// Saves to temp directory and returns a PickedAttachment
  /// Automatically compresses large images
  Future<PickedAttachment?> createFromBytes({
    required Uint8List bytes,
    required String mimeType,
    String? suggestedName,
  }) async {
    if (bytes.isEmpty) return null;

    if (isBitmap(bytes)) {
      if (bytes.length > maxBitmapSourceBytes) {
        _logSizeLimit(bytes.length, maxBitmapSourceBytes, AttachmentType.image);
        return null;
      }
      bytes = await bitmapToPng(bytes);
      mimeType = 'image/png';
    }
    // Determine extension from mime type
    final extension = _extensionFromMimeType(mimeType);
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final rawName = suggestedName ?? 'pasted_image_$timestamp$extension';
    final sanitizedName = p
        .basename(rawName.replaceAll(r'\', '/'))
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final fileName =
        sanitizedName.isEmpty || RegExp(r'^\.+$').hasMatch(sanitizedName)
        ? 'pasted_image_$timestamp$extension'
        : sanitizedName;

    // Save to cache directory (temp storage)
    final tempDir = await AppDirectories.getCacheDirectory(identity: identity);
    final tempPath = p.join(tempDir.path, fileName);
    final file = File(tempPath);
    await file.writeAsBytes(bytes);

    // Keep platform MIME information, including audio-only containers.
    final attachment = await _createAttachment(
      tempPath,
      suppliedMimeType: mimeType,
    );
    if (attachment == null) {
      // Clean up temp file if attachment creation failed
      try {
        await file.delete();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.storageTemporaryFileCleanupDegraded,
          error: error,
          stackTrace: stackTrace,
        );
        // Best-effort temp-file cleanup.
      }
      return null;
    }

    return attachment;
  }

  /// Get file extension from mime type
  String _extensionFromMimeType(String mimeType) {
    switch (mimeType.toLowerCase()) {
      case 'image/png':
        return '.png';
      case 'image/jpeg':
      case 'image/jpg':
        return '.jpg';
      case 'image/gif':
        return '.gif';
      case 'image/webp':
        return '.webp';
      case 'image/bmp':
        return '.bmp';
      case 'audio/wav':
      case 'audio/x-wav':
        return '.wav';
      case 'audio/mpeg':
        return '.mp3';
      case 'audio/mp4':
        return '.m4a';
      case 'audio/aac':
        return '.aac';
      case 'audio/ogg':
        return '.ogg';
      case 'audio/opus':
        return '.opus';
      case 'audio/flac':
        return '.flac';
      case 'audio/amr':
        return '.amr';
      case 'audio/3gpp':
        return '.3ga';
      case 'audio/webm':
        return '.webm';
      default:
        return '.png'; // Default to PNG for unknown image types
    }
  }
}

/// Optional operation-owned staging remains beneath the existing message tree.
/// A rolled-back row ID may be reused; its next operation must remain isolated.
Directory _attachmentCopyDirectory(
  Directory base,
  int messageId,
  String? operationId,
) {
  if (operationId == null) return Directory(p.join(base.path, '$messageId'));
  if (!RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  ).hasMatch(operationId)) {
    throw ArgumentError('Invalid attachment copy operation ID');
  }
  return Directory(p.join(base.path, '$messageId', operationId));
}
