// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:path/path.dart' as p;
import 'download_destination_service.dart';

import '../../core/errors/exceptions.dart';
import '../../shared/providers/app_localizations_provider.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/app_directories.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Provider for FileSaverService
final fileSaverServiceProvider = Provider<FileSaverService>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  return FileSaverService(
    identity: identity,
    downloads: DownloadDestinationService(
      identity: identity,
      unavailableNotice: () =>
          ref.read(appLocalizationsProvider).downloadLocationUnavailable,
    ),
  );
});

/// Service for saving files (images, documents, audio) to the device.
///
/// On mobile (Android/iOS), uses the Gal package to save to the device's
/// gallery/photos, which properly handles Android 11+ scoped storage and iOS
/// photo library permissions.
///
/// On desktop, saves to the Downloads/UnboundChat folder.
class FileSaverService {
  FileSaverService({
    this.identity = const LocalDataIdentity.guest(),
    DownloadDestinationService? downloads,
    @visibleForTesting bool? useGallery,
    @visibleForTesting Future<bool> Function()? galleryHasAccess,
    @visibleForTesting Future<bool> Function()? galleryRequestAccess,
    @visibleForTesting Future<void> Function(String path)? galleryPutImage,
    @visibleForTesting Future<Directory> Function()? cacheDirectory,
  }) : _downloads = downloads ?? DownloadDestinationService(identity: identity),
       _useGalleryOverride = useGallery,
       _galleryHasAccess =
           galleryHasAccess ?? (() => Gal.hasAccess(toAlbum: true)),
       _galleryRequestAccess =
           galleryRequestAccess ?? (() => Gal.requestAccess(toAlbum: true)),
       _galleryPutImage =
           galleryPutImage ?? ((path) => Gal.putImage(path, album: _albumName)),
       _cacheDirectory =
           cacheDirectory ??
           (() => AppDirectories.getCacheDirectory(identity: identity));

  final LocalDataIdentity identity;
  final DownloadDestinationService _downloads;
  final bool? _useGalleryOverride;
  final Future<bool> Function() _galleryHasAccess;
  final Future<bool> Function() _galleryRequestAccess;
  final Future<void> Function(String path) _galleryPutImage;
  final Future<Directory> Function() _cacheDirectory;

  static const String _albumName = 'UnboundChat';

  bool get _useGallery =>
      _useGalleryOverride ?? (Platform.isAndroid || Platform.isIOS);

  /// Save any file to the device's downloads folder
  /// Returns the path where the file was saved
  Future<String> saveFile(
    String sourcePath, {
    String? customName,
    bool Function()? isCurrent,
    bool promptIfUnconfigured = false,
  }) async {
    final file = File(sourcePath);
    if (!await file.exists()) {
      throw FileSaveException(
        'Source file does not exist',
        type: FileSaveFailureType.sourceUnavailable,
      );
    }

    final destination = await _downloads.saveFile(
      file,
      name: customName ?? p.basename(sourcePath),
      isCurrent: isCurrent,
      promptIfUnconfigured: promptIfUnconfigured,
    );
    if (destination == null) throw const DownloadCancelled();
    return destination;
  }

  /// Save an image file to the device's gallery (mobile) or downloads (desktop)
  /// Returns the path where the file was saved
  Future<String> saveImage(String sourcePath, {String? customName}) async {
    final file = File(sourcePath);
    if (!await file.exists()) {
      throw ImageSaveException(
        'Source file does not exist',
        type: FileSaveFailureType.sourceUnavailable,
      );
    }

    // On mobile, use Gal to save to gallery
    if (_useGallery) {
      return _saveToGallery(sourcePath);
    }

    // On desktop, save to downloads folder
    return saveFile(sourcePath, customName: customName);
  }

  /// Save image bytes to the device's gallery (mobile) or downloads (desktop)
  Future<String> saveImageBytes(
    Uint8List bytes, {
    required String fileName,
  }) async {
    // On mobile, use Gal to save bytes directly to gallery
    if (_useGallery) {
      return _saveImageBytesToGallery(bytes, fileName: fileName);
    }

    final destination = await _downloads.saveBytes(bytes, name: fileName);
    if (destination == null) throw const DownloadCancelled();
    return destination;
  }

  /// Save image to device gallery using Gal package (Android/iOS only)
  Future<String> _saveToGallery(String sourcePath) async {
    // Request access if needed
    final hasAccess = await _galleryHasAccess();
    if (!hasAccess) {
      final granted = await _galleryRequestAccess();
      if (!granted) {
        throw ImageSaveException(
          'Gallery access denied',
          type: FileSaveFailureType.permissionDenied,
        );
      }
    }

    try {
      await _galleryPutImage(sourcePath);
      return 'Gallery/$_albumName';
    } catch (e) {
      throw ImageSaveException(
        'Failed to save to gallery: $e',
        type: FileSaveFailureType.galleryOutcomeUnknown,
      );
    }
  }

  /// Save image bytes to device gallery using Gal package (Android/iOS only)
  Future<String> _saveImageBytesToGallery(
    Uint8List bytes, {
    required String fileName,
  }) async {
    // Request access if needed
    final hasAccess = await _galleryHasAccess();
    if (!hasAccess) {
      final granted = await _galleryRequestAccess();
      if (!granted) {
        throw ImageSaveException(
          'Gallery access denied',
          type: FileSaveFailureType.permissionDenied,
        );
      }
    }

    Directory? stagingDirectory;
    try {
      late final File tempFile;
      try {
        // Native work retains its own scratch until the handoff settles.
        final cacheDirectory = await _cacheDirectory();
        stagingDirectory = await cacheDirectory.createTemp('gallery-');
        tempFile = File(p.join(stagingDirectory.path, p.basename(fileName)));
        await tempFile.writeAsBytes(bytes);
      } catch (e) {
        throw ImageSaveException(
          'Failed to stage image for gallery: $e',
          type: FileSaveFailureType.stagingOutcomeUnknown,
        );
      }

      try {
        await _galleryPutImage(tempFile.path);
      } catch (e) {
        throw ImageSaveException(
          'Failed to save to gallery: $e',
          type: FileSaveFailureType.galleryOutcomeUnknown,
        );
      }
    } finally {
      // Even partial staging and rejected native work contain private bytes.
      if (stagingDirectory != null) {
        try {
          await stagingDirectory.delete(recursive: true);
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.storageImageGalleryCleanupDegraded,
            fields: {
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                AppErrorCode.fileSaveStagingOutcomeUnknown,
              ),
            },
            error: error,
          );
        }
      }
    }

    return 'Gallery/$_albumName';
  }

  /// Get the display name for the save location
  Future<String> getSaveLocationName() async {
    if (Platform.isAndroid || Platform.isIOS) {
      return 'Gallery/$_albumName';
    } else if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      return 'Downloads/$_albumName';
    }
    return 'Documents';
  }
}

enum FileSaveFailureType {
  sourceUnavailable,
  permissionDenied,
  destinationOutcomeUnknown,
  stagingOutcomeUnknown,
  galleryOutcomeUnknown,
}

/// Exception thrown when file save fails.
class FileSaveException with LoggableError implements Exception {
  final String message;
  final FileSaveFailureType type;

  FileSaveException(this.message, {required this.type});

  @override
  String get errorCode => switch (type) {
    FileSaveFailureType.sourceUnavailable =>
      AppErrorCode.fileSaveSourceUnavailable,
    FileSaveFailureType.permissionDenied =>
      AppErrorCode.fileSavePermissionDenied,
    FileSaveFailureType.destinationOutcomeUnknown =>
      AppErrorCode.fileSaveDestinationOutcomeUnknown,
    FileSaveFailureType.stagingOutcomeUnknown =>
      AppErrorCode.fileSaveStagingOutcomeUnknown,
    FileSaveFailureType.galleryOutcomeUnknown =>
      AppErrorCode.fileSaveGalleryOutcomeUnknown,
  };

  @override
  Map<String, LogValue> get fields => {'saveType': LogValue.name(type)};

  @override
  String toString() => 'FileSaveException: $message';
}

/// Backward compatibility aliases
typedef ImageSaveException = FileSaveException;
