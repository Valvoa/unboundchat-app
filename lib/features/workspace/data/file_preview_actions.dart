// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:mime/mime.dart';

import '../../../core/local_data/local_data_identity.dart';
import '../../../services/file/download_destination_service.dart';
import '../../../services/file/image_saver_service.dart';
import '../../../services/file/file_picker_service.dart';
import '../../../core/errors/exceptions.dart';
import '../../../shared/providers/app_localizations_provider.dart';

/// Uses a specific declared type, otherwise the file name and optional header.
String? filePreviewMimeType(
  String name,
  String? declared, {
  List<int>? headerBytes,
}) {
  final type = declared?.split(';').first.trim().toLowerCase();
  const generic = {
    'application/octet-stream',
    'binary/octet-stream',
    'application/unknown',
    'application/x-binary',
  };
  return type == null || type.isEmpty || generic.contains(type)
      ? lookupMimeType(name, headerBytes: headerBytes)
      : type;
}

/// A timed-out or interrupted write cannot be reported as a confirmed failure.
bool filePreviewSaveOutcomeUnknown(Object error) =>
    error is TimeoutException ||
    error is LoggableError &&
        switch (error.errorCode) {
          AppErrorCode.fileSaveDestinationOutcomeUnknown ||
          AppErrorCode.fileSaveStagingOutcomeUnknown ||
          AppErrorCode.fileSaveGalleryOutcomeUnknown => true,
          _ => false,
        };

/// File access for previews of attachments which are already on this device.
final filePreviewActionsProvider = Provider<FilePreviewActions>(
  FilePreviewActions.new,
);

/// Keeps local file I/O out of the viewer and caps its memory use.
class FilePreviewActions {
  /// Creates actions for this provider scope.
  FilePreviewActions(this._ref);

  /// The provider scope owning these actions.
  final Ref _ref;

  /// Saves images to Photos/Gallery or Downloads through the existing saver.
  /// Other files use the shared destination policy, including mobile dialogs.
  Future<String?> save({
    required Uint8List bytes,
    required String name,
    required String? mimeType,
    required String dialogTitle,
  }) async {
    final type = filePreviewMimeType(name, mimeType, headerBytes: bytes);
    if (type?.startsWith('image/') ?? false) {
      return _ref
          .read(fileSaverServiceProvider)
          .saveImageBytes(bytes, fileName: name);
    }
    return DownloadDestinationService(
      identity: _ref.read(localDataIdentityProvider),
      unavailableNotice: () =>
          _ref.read(appLocalizationsProvider).downloadLocationUnavailable,
    ).saveBytes(bytes, name: name);
  }

  /// Shares this exact preview snapshot rather than reopening a newer revision.
  Future<void> share({
    required Uint8List bytes,
    required String name,
    required String? mimeType,
    required Rect origin,
  }) async {
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile.fromData(bytes, mimeType: mimeType)],
        fileNameOverrides: [name],
        sharePositionOrigin: origin,
      ),
    );
  }

  /// Keeps accepted attachments readable while bounding growth during a read.
  Future<Uint8List> readLocal(String path) async {
    const limit = FilePickerService.maxImageSize;
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in File(path).openRead(0, limit + 1)) {
      if (bytes.length + chunk.length > limit) {
        throw const FileSystemException('Preview byte limit exceeded');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }
}
