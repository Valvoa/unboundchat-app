// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/native_dialog_scope.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'download_location.dart';
import 'android_download_tree.dart';

/// A refusal or uncertain save outcome that carries no private destination data.
final class DownloadDestinationException
    with LoggableError
    implements Exception {
  const DownloadDestinationException({required this.unknown});
  final bool unknown;
  @override
  String get errorCode => unknown
      ? AppErrorCode.fileSaveDestinationOutcomeUnknown
      : AppErrorCode.downloadLocationUnavailable;
  @override
  Map<String, LogValue> get fields => const {};
  @override
  String toString() => 'Download destination unavailable';
}

final downloadDestinationServiceProvider = Provider<DownloadDestinationService>(
  (ref) => DownloadDestinationService(
    identity: ref.watch(localDataIdentityProvider),
  ),
);

/// The only destination policy for single-file user downloads. Explicit
/// conversation, diagnostic, artifact and backup exports do not use it.
class DownloadDestinationService {
  DownloadDestinationService({
    this.identity = const LocalDataIdentity.guest(),
    TargetPlatform? platform,
    Future<DownloadLocation> Function()? location,
    Future<Directory?> Function()? downloadsDirectory,
    Future<String?> Function(String name, Uint8List? bytes)? saveDialog,
    Future<void> Function(File file, Uint8List bytes)? writeBytes,
    AndroidDownloadTree? androidTree,
    String Function()? unavailableNotice,
  }) : platform = platform ?? defaultTargetPlatform,
       _location = location ?? (() => readDownloadLocation(identity)),
       _downloadsDirectory = downloadsDirectory ?? getDownloadsDirectory,
       _saveDialog = saveDialog ?? _pickSaveFile,
       _writeBytes = writeBytes ?? _write,
       _androidTree = androidTree ?? const AndroidDownloadTree(),
       _unavailableNotice =
           unavailableNotice ?? AndroidDownloadTree.defaultUnavailableNotice;

  final LocalDataIdentity identity;
  final TargetPlatform platform;
  final Future<DownloadLocation> Function() _location;
  final Future<Directory?> Function() _downloadsDirectory;
  final Future<String?> Function(String, Uint8List?) _saveDialog;
  final Future<void> Function(File, Uint8List) _writeBytes;
  final AndroidDownloadTree _androidTree;
  final String Function() _unavailableNotice;
  static int _nextOperation = 0;

  bool get _mobile =>
      platform == TargetPlatform.android || platform == TargetPlatform.iOS;

  static Future<String?> _pickSaveFile(String name, Uint8List? bytes) =>
      NativeDialogScope.run(
        () => FilePicker.saveFile(fileName: name, bytes: bytes),
      );

  static Future<void> _write(File file, Uint8List bytes) async {
    await file.writeAsBytes(bytes, flush: true);
  }

  Future<String> defaultPath() async {
    final downloads = await _downloadsDirectory();
    if (downloads == null) {
      throw const DownloadDestinationException(unknown: false);
    }
    return p.join(downloads.path, 'UnboundChat');
  }

  Future<String?> saveBytes(Uint8List bytes, {String? name}) => _save(
    name: name,
    byteCount: bytes.length,
    mobileBytes: () async => bytes,
    write: (file) => _writeBytes(file, bytes),
  );

  /// Desktop source copies stream rather than materializing the whole file.
  Future<String?> saveFile(
    File source, {
    String? name,
    bool Function()? isCurrent,
    bool promptIfUnconfigured = false,
  }) async {
    return _save(
      name: name ?? p.basename(source.path),
      isCurrent: isCurrent,
      promptIfUnconfigured: promptIfUnconfigured,
      byteCount: await source.length(),
      mobileBytes: source.readAsBytes,
      write: (destination) async {
        final handle = await destination.open(mode: FileMode.writeOnly);
        try {
          await for (final chunk in source.openRead()) {
            await handle.writeFrom(chunk);
          }
          await handle.flush();
        } finally {
          await handle.close();
        }
      },
    );
  }

  Future<String?> _save({
    required String? name,
    bool Function()? isCurrent,
    bool promptIfUnconfigured = false,
    required int byteCount,
    required Future<Uint8List> Function() mobileBytes,
    required Future<void> Function(File) write,
  }) async {
    final operation = ++_nextOperation;
    final watch = Stopwatch()..start();
    String? mode;
    Map<String, LogValue> fields() => downloadSaveFields(
      operationId: operation,
      mode: mode,
      elapsed: watch.elapsed,
      byteCount: byteCount,
    );
    AppLogger.instance.event(
      LogEvents.storageDownloadStarted,
      fields: fields(),
    );
    var dispatched = false;
    File? ownedPartial;
    try {
      final location = (await _location()).forPlatform(platform);
      mode = location.modeToken;
      if (isCurrent?.call() == false) {
        AppLogger.instance.event(
          LogEvents.storageDownloadCancelled,
          fields: fields(),
        );
        return null;
      }
      final fileName = sanitizeDownloadName(name);
      String? destination;
      if (platform == TargetPlatform.android &&
          !location.askEveryTime &&
          location.androidTreeUri != null) {
        final bytes = await mobileBytes();
        if (isCurrent?.call() == false) {
          AppLogger.instance.event(
            LogEvents.storageDownloadCancelled,
            fields: fields(),
          );
          return null;
        }
        dispatched = true;
        try {
          destination = await _androidTree.write(
            location.androidTreeUri!,
            fileName,
            bytes,
          );
        } on PlatformException catch (error) {
          // Native reports revoked ONLY before document creation. A write that
          // may have published bytes must never trigger a second export.
          if (error.code == AppErrorCode.downloadLocationUnavailable) {
            // Native confirms this refusal before document creation. Preserve
            // that certainty without redirecting the failed save.
            dispatched = false;
            rethrow;
          }
          if (error.code != AppErrorCode.downloadTreePermissionRevoked) rethrow;
          dispatched = false;
          AppLogger.instance.event(
            LogEvents.storageDownloadDegraded,
            fields: {
              ...fields(),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                AppErrorCode.downloadTreePermissionRevoked,
              ),
            },
          );
          await _androidTree.showUnavailableNotice(_unavailableNotice());
          mode = 'ask';
        }
      }
      if (destination == null) {
        if (location.askEveryTime ||
            platform == TargetPlatform.android ||
            promptIfUnconfigured && location.customPath == null) {
          mode = 'ask';
          // Mobile paths are opaque receipts. Never reopen Android document URIs.
          final bytes = _mobile ? await mobileBytes() : null;
          if (isCurrent?.call() == false) {
            AppLogger.instance.event(
              LogEvents.storageDownloadCancelled,
              fields: fields(),
            );
            return null;
          }
          dispatched = true;
          destination = await _saveDialog(fileName, bytes);
          if (destination == null || isCurrent?.call() == false) {
            AppLogger.instance.event(
              LogEvents.storageDownloadCancelled,
              fields: fields(),
            );
            return null;
          }
          if (!_mobile) {
            // A sibling stage keeps interrupted writes away from user files;
            // same-directory rename publishes the complete download atomically.
            final stage = await _allocate(
              File(destination).parent,
              '.unboundchat-download-${DateTime.now().microsecondsSinceEpoch}'
              '-$operation.partial',
            );
            ownedPartial = stage;
            await write(stage);
            await stage.rename(destination);
            ownedPartial = null;
          }
        } else {
          final path = location.customPath ?? await defaultPath();
          final directory = Directory(path);
          if (location.customPath == null) {
            await directory.create(recursive: true);
          } else if (!await directory.exists()) {
            throw const DownloadDestinationException(unknown: false);
          }
          if (isCurrent?.call() == false) {
            AppLogger.instance.event(
              LogEvents.storageDownloadCancelled,
              fields: fields(),
            );
            return null;
          }
          final file = await _allocate(directory, fileName);
          ownedPartial = file;
          destination = file.path;
          dispatched = true;
          await write(file);
          ownedPartial = null;
        }
      }
      AppLogger.instance.event(LogEvents.storageDownloadOk, fields: fields());
      return destination;
    } catch (error) {
      // Only exclusively allocated files belong to us, including dialog stages.
      // Never remove the user-selected final path after a failed save.
      if (ownedPartial != null) {
        try {
          await ownedPartial.delete();
        } catch (cleanupError) {
          AppLogger.instance.event(
            LogEvents.storageDownloadDegraded,
            fields: {
              ...fields(),
              'phase': LogValue.token('cleanup'),
              'errorRuntimeType': LogValue.errorType(cleanupError),
              'errorCode': LogValue.errorCode(
                AppErrorCode.fileSaveDestinationOutcomeUnknown,
              ),
            },
          );
        }
      }
      final unknown =
          error is TimeoutException ||
          error is DownloadDestinationException && error.unknown ||
          dispatched;
      final failure = DownloadDestinationException(unknown: unknown);
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.storageDownloadTimedOut
            : unknown
            ? LogEvents.storageDownloadDegraded
            : LogEvents.storageDownloadFailed,
        fields: {
          ...fields(),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(failure.errorCode),
        },
      );
      throw failure;
    }
  }

  static Future<File> _allocate(Directory directory, String name) async {
    final extension = p.extension(name);
    final stem = p.basenameWithoutExtension(name);
    for (var index = 0; ; index++) {
      final file = File(
        p.join(directory.path, index == 0 ? name : '$stem ($index)$extension'),
      );
      try {
        // Exclusive creation arbitrates across concurrent callers/processes.
        return await file.create(exclusive: true);
      } on FileSystemException catch (error) {
        if (!const {17, 80, 183}.contains(error.osError?.errorCode)) rethrow;
      }
    }
  }
}

/// Keep the final display component and extension; remove platform authority.
String sanitizeDownloadName(String? name) {
  var value = (name ?? '')
      .split(RegExp(r'[/\\]'))
      .last
      .replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f<>:"|?*]'), '')
      .trim()
      .replaceFirst(RegExp(r'[. ]+$'), '');
  if (value.isEmpty || value == '.' || value == '..') {
    return 'unboundchat_${DateTime.now().microsecondsSinceEpoch}';
  }
  if (RegExp(
    r'^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|CLOCK\$|COM[1-9¹²³]|LPT[1-9¹²³])(?:[ .]*\.|[ .]*$)',
    caseSensitive: false,
  ).hasMatch(value)) {
    value = '_$value';
  }
  return value;
}
