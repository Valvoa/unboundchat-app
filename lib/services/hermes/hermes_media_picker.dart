// SPDX-License-Identifier: MIT
import 'package:file_picker/file_picker.dart';
import '../../core/utils/native_dialog_scope.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/desktop_takeover/domain/desktop_viewer.dart';
import '../../core/errors/exceptions.dart';
import '../file/image_saver_service.dart';
import 'hermes_media_android_export_provider.dart';
import '../../features/hermes/hermes_media_android_export_port.dart';
import '../../core/async/bounded.dart';
import '../../core/storage/owned_file_lock.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:share_plus/share_plus.dart';
import 'package:uuid/uuid.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:mime/mime.dart';

import '../../features/hermes/hermes_media.dart';
import '../../core/config/interaction_budgets.dart';
import '../file/file_picker_service.dart';
import '../security/app_lock_service.dart';

/// Plugin support, separate from relay configuration and account admission.
/// file_picker 11 implements pickFiles on Android, Linux, Windows and macOS.
/// iOS admission stays off until its existing transfer path is qualified.
bool hermesMediaPickingSupportedOn(TargetPlatform platform) =>
    !kIsWeb &&
    switch (platform) {
      TargetPlatform.android ||
      TargetPlatform.linux ||
      TargetPlatform.windows ||
      TargetPlatform.macOS => true,
      TargetPlatform.iOS || TargetPlatform.fuchsia => false,
    };

/// record 6 delegates to native recording implementations on all five OSes.
/// Linux's implementation runs parecord and ffmpeg; permission/start can fail.
bool hermesVoiceRecordingSupportedOn(TargetPlatform platform) =>
    !kIsWeb && platform != TargetPlatform.fuchsia;

/// Named values give tests the same support table used by gates and controls.
typedef HermesMediaCapabilities = ({
  TargetPlatform platform,
  bool canPick,
  bool canSave,
  bool canShare,
  bool canRecord,
  bool viewerAvailable,
});

HermesMediaCapabilities hermesMediaCapabilities({
  required TargetPlatform platform,
  HermesMediaAndroidExportPort? androidExport,
}) => (
  platform: platform,
  canPick: hermesMediaPickingSupportedOn(platform),
  canSave:
      !kIsWeb &&
      switch (platform) {
        TargetPlatform.android => androidExport?.canSave == true,
        TargetPlatform.linux ||
        TargetPlatform.windows ||
        TargetPlatform.macOS ||
        TargetPlatform.iOS => true,
        TargetPlatform.fuchsia => false,
      },
  canShare:
      !kIsWeb &&
      switch (platform) {
        TargetPlatform.android => androidExport?.canShare == true,
        // share_plus 12.0.1 windows/share_plus_plugin.cpp:195-201 registers
        // DataRequested, shows the sheet, then immediately returns. The vault
        // would delete its temporary file before the recipient finishes.
        TargetPlatform.windows => false,
        // share_plus 12.0.1 SharePlusMacosPlugin.swift:102-105 reports the
        // chooser's selection, not that the target finished reading the
        // vault's temporary file, so macOS has the Windows problem too.
        TargetPlatform.macOS => false,
        TargetPlatform.iOS => true,
        // share_plus 12.0.1 lib/src/share_plus_linux.dart:20-22 rejects files.
        TargetPlatform.linux || TargetPlatform.fuchsia => false,
      },
  canRecord: hermesVoiceRecordingSupportedOn(platform),
  viewerAvailable: desktopViewerAvailableOn(platform),
);

final hermesMediaCapabilitiesProvider = Provider<HermesMediaCapabilities>((
  ref,
) {
  final platform = defaultTargetPlatform;
  final native = platform == TargetPlatform.android
      ? ref.watch(hermesNativeMediaExportProvider)
      : null;
  if (native?.error case final error?) {
    AppLogger.instance.event(
      LogEvents.uiHermesChatActionFailed,
      releaseVisible: true,
      fields: asyncFailureFields(
        error,
        source: 'hermes_media_picker',
        operation: 'export_capabilities',
        category: 'storage',
      ),
    );
  }
  final androidExport = native?.asData?.value;
  return hermesMediaCapabilities(
    platform: platform,
    androidExport: androidExport,
  );
});

/// Subscription seam for one startup snapshot, then only changed values.
final hermesMediaCapabilityLoggingProvider = Provider<void>((ref) {
  ref.listen(hermesMediaCapabilitiesProvider, (previous, current) {
    if (previous == current) return;
    AppLogger.instance.event(
      LogEvents.uiHermesCapabilitiesObserved,
      releaseVisible: true,
      fields: {
        'platform': LogValue.name(current.platform),
        'canPick': LogValue.flag(current.canPick),
        'canSave': LogValue.flag(current.canSave),
        'canShare': LogValue.flag(current.canShare),
        'canRecord': LogValue.flag(current.canRecord),
        'viewerAvailable': LogValue.flag(current.viewerAvailable),
      },
    );
  }, fireImmediately: true);
});

/// Platform picking/export wrapped in the same app-lock and vault lifetimes.
final class HermesMediaPicker
    implements HermesMediaPickerPort, HermesMediaDropPort {
  HermesMediaPicker({
    required this.files,
    required this.vault,
    required this.platformInteractions,
    this.androidExport,
    FileSaverService? fileSaver,
  }) : fileSaver = fileSaver ?? FileSaverService(identity: files.identity);

  final FileSaverService fileSaver;
  final HermesMediaAndroidExportPort? androidExport;
  final FilePickerService files;
  final HermesMediaVaultPort vault;
  final TrustedPlatformInteractionRunner platformInteractions;

  HermesMediaCapabilities get capabilities => hermesMediaCapabilities(
    platform: defaultTargetPlatform,
    androidExport: androidExport,
  );

  @override
  bool get canSave => capabilities.canSave;
  @override
  bool get canShare => capabilities.canShare;
  @override
  bool get canExport => canSave || canShare;

  @override
  Future<Uint8List> readDraftBytes(HermesMediaAssetVersion version) =>
      vault.readVerifiedBytes(version);

  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    await _select(
      isCurrent: isCurrent,
      onCancel: onCancel,
      use: use,
      onReport: onReport,
    );
  }

  @override
  Future<void> drop({
    required List<String> paths,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) => _select(
    paths: paths,
    isCurrent: isCurrent,
    onCancel: onCancel,
    use: use,
    onReport: onReport,
  );

  Future<void> _select({
    List<String>? paths,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    final operation = paths == null ? 'pick' : 'drop';
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiHermesChatActionStarted,
      releaseVisible: true,
      fields: {
        'operation': LogValue.token(operation),
        'platform': LogValue.name(defaultTargetPlatform),
      },
    );
    try {
      await _pick(
        paths: paths,
        isCurrent: isCurrent,
        onCancel: onCancel,
        use: use,
        onReport: (report) {
          // Selection ends here; the returned future still owns every draft's
          // vault hold until it is sent, removed or its route goes away.
          AppLogger.instance.event(
            report.rejected > 0
                ? LogEvents.uiHermesChatActionDegraded
                : report.accepted > 0
                ? LogEvents.uiHermesChatActionOk
                : LogEvents.uiHermesChatActionCancelled,
            releaseVisible: true,
            fields: {
              'operation': LogValue.token(operation),
              'platform': LogValue.name(defaultTargetPlatform),
              'acceptedCount': LogValue.count(report.accepted),
              'rejectedCount': LogValue.count(report.rejected),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
              if (report.rejected > 0) ...{
                'reason': LogValue.token('files_skipped'),
                'errorRuntimeType': LogValue.errorType(
                  const FormatException('selection_refused'),
                ),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.attachmentMetadataInvalid,
                ),
              },
            },
          );
          onReport?.call(report);
        },
      );
    } catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.uiHermesChatActionTimedOut
            : LogEvents.uiHermesChatActionFailed,
        releaseVisible: true,
        fields: {
          ...asyncFailureFields(
            error,
            source: 'hermes_media_picker',
            operation: operation,
            category: 'storage',
          ),
          'operation': LogValue.token(operation),
          'platform': LogValue.name(defaultTargetPlatform),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      rethrow;
    }
  }

  Future<void> _pick({
    List<String>? paths,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    final rejected = <String>[];
    final returnedPaths = <String>{};
    Future<void> releasePaths(List<String> pathsToRelease) async {
      if (paths != null) return;
      // Each returned path is released once, never a later replacement at it.
      final targets = [
        for (final path in pathsToRelease)
          if (returnedPaths.remove(path)) path,
      ];
      await Future.wait(targets.map(_removeAndroidPickerCopy));
    }

    Future<void> releaseInputs() =>
        releasePaths(returnedPaths.toList(growable: false));

    // One live hold per accepted file. They are collected rather than awaited
    // in turn: every draft pins its own asset until the composer releases it,
    // and a second file must not wait for the first to be sent.
    final holds = <Future<void>>[];
    var accepted = 0;
    var refused = 0;
    var reported = false;
    OwnedFileLockBusy? ownerBusy;
    StackTrace? ownerBusyStack;
    void report() {
      if (reported) return;
      reported = true;
      onReport?.call(
        HermesMediaPickReport(accepted: accepted, rejected: refused),
      );
    }

    try {
      final picked = paths == null
          ? await files.pickProjectFiles(
              maxSourceBytes: FilePickerService.maxBitmapSourceBytes,
              rejectedFiles: rejected,
            )
          : [
              for (final path in paths)
                PickedAttachment(
                  path: path,
                  name: p.basename(path),
                  size: 0,
                  mimeType: lookupMimeType(path) ?? 'application/octet-stream',
                  type: FilePickerService.classifyAttachment(
                    path,
                    lookupMimeType(path) ?? 'application/octet-stream',
                  ),
                ),
            ];
      returnedPaths.addAll(picked.map((file) => file.path));
      returnedPaths.addAll(rejected);
      if (paths == null && returnedPaths.isNotEmpty) await _joinPickerResume();
      if (!isCurrent()) {
        report();
        return;
      }
      // Files the picker service already refused (size, type) are counted, not
      // thrown: they must not discard the files that are fine.
      refused = rejected.length;
      if (picked.isEmpty) {
        report();
        return;
      }
      for (final file in picked) {
        if (!isCurrent()) break;
        final kind = file.mimeType.startsWith('image/')
            ? HermesMediaKind.image
            : file.mimeType.startsWith('video/')
            ? HermesMediaKind.video
            : file.mimeType.startsWith('audio/')
            ? HermesMediaKind.audio
            : HermesMediaKind.document;
        final handed = Completer<void>();
        final hold =
            importAndUse(
              path: file.path,
              name: file.name,
              mimeType: file.mimeType,
              kind: kind,
              isCurrent: isCurrent,
              onCancel: onCancel,
              use: (asset) async {
                // Encryption and this file's source read have settled before the
                // draft is exposed, so its returned copy can go now.
                await releasePaths([file.path]);
                accepted++;
                if (!handed.isCompleted) handed.complete();
                if (isCurrent()) await use(asset);
              },
            ).catchError((Object error, StackTrace stackTrace) {
              AppLogger.instance.event(
                error is TimeoutException
                    ? LogEvents.syncHermesSessionTimedOut
                    : LogEvents.syncHermesSessionDegraded,
                fields: asyncFailureFields(
                  error,
                  source: 'hermes_media_picker',
                  operation: 'pick',
                  category: 'sync',
                ),
              );

              if (error is OwnedFileLockBusy) {
                // The composer owns one reason-token log and restart message.
                // Keep this error out of the ordinary skipped-file count.
                ownerBusy = error;
                ownerBusyStack = stackTrace;
                return;
              }
              // A rejected or failed import is one refused file, not a failed
              // batch. The count is what the caller reports.
              refused++;
              AppLogger.instance.event(
                LogEvents.storageHermesMediaDegraded,
                fields: asyncFailureFields(
                  error,
                  source: 'hermes_media_picker',
                  operation: 'import',
                  category: 'storage',
                ),
                error: error,
                stackTrace: stackTrace,
              );
            });
        holds.add(hold);
        // Proceed once this file is either a draft or finished failing, so the
        // hand-offs keep pick order while their holds stay live.
        await Future.any([handed.future, hold]);
        if (ownerBusy != null) break;
      }
      report();
      await Future.wait(holds);
    } finally {
      await releaseInputs();
      await Future.wait(holds);
    }
    if (ownerBusy case final error?) {
      Error.throwWithStackTrace(error, ownerBusyStack!);
    }
  }

  Future<void> _joinPickerResume() async {
    final binding = WidgetsBinding.instance;
    bool resumed() =>
        binding.lifecycleState == null ||
        binding.lifecycleState == AppLifecycleState.resumed;
    if (resumed()) return;
    // Native dialogs can return before Flutter delivers the resumed event on
    // desktop too. An inactive window is not evidence that the route changed.
    // Join focus restoration before checking the original account and route.
    final ready = Completer<void>();
    final listener = AppLifecycleListener(
      binding: binding,
      onStateChange: (state) {
        if (state == AppLifecycleState.resumed && !ready.isCompleted) {
          ready.complete();
        }
      },
    );
    try {
      if (resumed()) return;
      await bounded(
        ready.future,
        within: InteractionBudgets.provider,
        onTimeout: LogEvents.storageHermesMediaDegraded,
      );
    } finally {
      listener.dispose();
    }
  }

  Future<void> _removeAndroidPickerCopy(String path) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    final cache = await getTemporaryDirectory();
    final parts = p.split(p.relative(path, from: cache.path));
    // file_picker 11 creates a fresh cache/file_picker/<millis>/<name> copy.
    // Other platforms and direct document paths remain caller-owned originals.
    if (parts.length != 3 ||
        parts[0] != 'file_picker' ||
        !RegExp(r'^[0-9]{13,}$').hasMatch(parts[1])) {
      return;
    }
    final pickerRoot = p.join(cache.path, parts[0]);
    final selectionRoot = p.join(pickerRoot, parts[1]);
    for (final directory in [cache.path, pickerRoot, selectionRoot]) {
      if (await FileSystemEntity.type(directory, followLinks: false) !=
          FileSystemEntityType.directory) {
        return;
      }
    }
    final copy = File(p.join(selectionRoot, parts[2]));
    if (await FileSystemEntity.type(copy.path, followLinks: false) ==
        FileSystemEntityType.file) {
      await copy.delete();
    }
  }

  static bool _acceptImageMetadata(String name, String mimeType) {
    final supported = HermesMediaStoreIntent.imageMimeTypes.contains(mimeType);
    if (supported &&
        name.runes.length <= HermesMediaStoreIntent.maximumNameRunes) {
      return true;
    }
    AppLogger.instance.event(
      LogEvents.storageFilePickerDegraded,
      fields: {
        'mode': LogValue.token('image_header'),
        'reason': LogValue.token(
          supported ? 'image_name_too_long' : 'unsupported_image_type',
        ),
        'fallback': LogValue.token('original_metadata'),
      },
    );
    return false;
  }

  /// Imported bytes never enter the ordinary attachment/model pipeline.
  Future<void> importAndUse({
    required String path,
    required String name,
    required String mimeType,
    required HermesMediaKind kind,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
  }) async {
    final file = File(path);
    final size = await file.length();
    if (kind != HermesMediaKind.voice &&
        size <= FilePickerService.maxBitmapSourceBytes) {
      final image = await FilePickerService.imageFileMetadata(
        path,
        name,
        mimeType,
      );
      if (image.bitmap) {
        if (!isCurrent()) return;
        final png = await FilePickerService.bitmapFileToPng(path);
        final converted = FilePickerService.imageMetadata(
          png,
          name,
          'image/png',
        );
        return importBytesAndUse(
          bytes: png,
          name: _acceptImageMetadata(converted.name, converted.mimeType)
              ? converted.name
              : name,
          mimeType: 'image/png',
          kind: HermesMediaKind.image,
          isCurrent: isCurrent,
          onCancel: onCancel,
          use: use,
        );
      }
      if (image.mimeType.startsWith('image/') &&
          _acceptImageMetadata(image.name, image.mimeType)) {
        kind = HermesMediaKind.image;
        name = image.name;
        mimeType = image.mimeType;
      }
    }
    final intent = HermesMediaStoreIntent(
      version: HermesMediaAssetVersion(const Uuid().v4(), 1),
      direction: HermesMessageDirection.outbound,
      kind: kind,
      mimeType: mimeType,
      displayName: name,
      size: size,
    );
    await _importAndUse(
      intent: intent,
      plaintext: file.openRead(),
      isCurrent: isCurrent,
      onCancel: onCancel,
      use: use,
    );
  }

  @override
  Future<void> importBytesAndUse({
    required Uint8List bytes,
    required String name,
    required String mimeType,
    required HermesMediaKind kind,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
  }) => _importAndUse(
    intent: HermesMediaStoreIntent(
      version: HermesMediaAssetVersion(const Uuid().v4(), 1),
      direction: HermesMessageDirection.outbound,
      kind: kind,
      mimeType: mimeType,
      displayName: name,
      size: bytes.length,
    ),
    plaintext: _byteImportChunks(bytes),
    isCurrent: isCurrent,
    onCancel: onCancel,
    use: use,
  );

  Stream<List<int>> _byteImportChunks(Uint8List bytes) async* {
    // The vault refuses unbounded source chunks even for in-memory imports.
    const chunkBytes = 256 * 1024;
    for (var offset = 0; offset < bytes.length; offset += chunkBytes) {
      final end = offset + chunkBytes;
      yield Uint8List.sublistView(
        bytes,
        offset,
        end < bytes.length ? end : bytes.length,
      );
    }
  }

  Future<void> _importAndUse({
    required HermesMediaStoreIntent intent,
    required Stream<List<int>> plaintext,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
  }) async {
    try {
      intent.validate();
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiHermesAttachmentBlocked,
        releaseVisible: true,
        fields: {
          'reason': LogValue.token(
            intent.size > hermesMediaMaximumBytes
                ? 'size_limit'
                : intent.size < 1
                ? 'empty_file'
                : 'unsupported_metadata',
          ),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            intent.size > hermesMediaMaximumBytes
                ? AppErrorCode.privateFileReadTooLarge
                : AppErrorCode.attachmentMetadataInvalid,
          ),
        },
      );
      rethrow;
    }
    if (!isCurrent()) return;
    // This outer owner can stop a draft or native operation on partition loss.
    await vault.withTemporaryFile<void>(
      extension: 'hold',
      onCancel: onCancel,
      action: (_) async {
        final writer = await vault.beginStore(intent);
        HermesMediaReadLease? hold;
        try {
          final asset = await writer.write(plaintext);
          if (!isCurrent()) return;
          // Keep the writer while acquiring the draft hold: GC has no gap.
          hold = await vault.openVerifiedRead(asset.version);
          await writer.close();
          if (isCurrent()) await use(asset);
        } finally {
          await hold?.close();
          await writer.close();
        }
      },
    );
    if (isCurrent()) await vault.collectUnused();
  }

  @override
  Future<HermesMediaExportResult> export({
    required HermesStoredMedia asset,
    required HermesMediaExportMode mode,
    required bool Function() isCurrent,
    HermesMediaExportScope? scope,
    bool promptIfUnconfigured = false,
    void Function(String path)? onSaved,
  }) async {
    return _observeMediaOperation(
      'export_${mode.name}',
      () => _export(
        asset: asset,
        mode: mode,
        isCurrent: isCurrent,
        scope: scope,
        promptIfUnconfigured: promptIfUnconfigured,
        onSaved: onSaved,
      ),
    );
  }

  Future<HermesMediaExportResult> _export({
    required HermesStoredMedia asset,
    required HermesMediaExportMode mode,
    required bool Function() isCurrent,
    HermesMediaExportScope? scope,
    bool promptIfUnconfigured = false,
    void Function(String path)? onSaved,
  }) async {
    final share = mode == HermesMediaExportMode.share;
    if (mode == HermesMediaExportMode.view) {
      // Only Android's owner-bound export can hand another app a read-only
      // look without writing a copy somewhere the user would have to clean up.
      // Everywhere else this is an absent capability, not a failure.
      if (defaultTargetPlatform != TargetPlatform.android ||
          androidExport?.canView != true) {
        return HermesMediaExportResult.noHandler;
      }
      return _androidExport(
        asset,
        mode,
        isCurrent,
        scope ?? HermesMediaExportScope(),
      );
    }
    if (!(share ? canShare : canSave)) {
      throw const HermesMediaUnavailableException();
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      return _androidExport(
        asset,
        mode,
        isCurrent,
        scope ?? HermesMediaExportScope(),
      );
    }
    var cancelled = false;
    return vault.withTemporaryFile<HermesMediaExportResult>(
      version: asset.version,
      extension: 'bin',
      onCancel: () {
        cancelled = true;
      },
      action: (path) async {
        if (cancelled || !isCurrent()) return HermesMediaExportResult.cancelled;
        if (share) {
          final result = await platformInteractions
              .runTrustedPlatformInteraction(
                () => SharePlus.instance.share(
                  ShareParams(
                    files: [XFile(path, mimeType: asset.mimeType)],
                    fileNameOverrides: [asset.displayName],
                  ),
                ),
              );
          if (cancelled ||
              !isCurrent() ||
              result.status == ShareResultStatus.dismissed) {
            return HermesMediaExportResult.cancelled;
          }
          return result.status == ShareResultStatus.success
              ? HermesMediaExportResult.shared
              : HermesMediaExportResult.unconfirmed;
        }
        final String destination;
        if (defaultTargetPlatform == TargetPlatform.iOS) {
          // Preserve the existing mobile picker. Desktop uses ordinary chat's
          // Downloads/UnboundChat saver and the same verified-output receipt.
          final bytes = await File(path).readAsBytes();
          if (cancelled || !isCurrent()) {
            return HermesMediaExportResult.cancelled;
          }
          final selected = await platformInteractions
              .runTrustedPlatformInteraction(
                () => NativeDialogScope.run(
                  () => FilePicker.saveFile(
                    fileName: asset.displayName,
                    bytes: bytes,
                  ),
                ),
              );
          if (selected == null || cancelled || !isCurrent()) {
            return HermesMediaExportResult.cancelled;
          }
          if (!p.isAbsolute(selected)) {
            return HermesMediaExportResult.unconfirmed;
          }
          destination = selected;
          final type = await FileSystemEntity.type(
            destination,
            followLinks: false,
          );
          if (type != FileSystemEntityType.file &&
              type != FileSystemEntityType.notFound) {
            return HermesMediaExportResult.unconfirmed;
          }
          final handle = await File(destination).open(mode: FileMode.writeOnly);
          try {
            await handle.writeFrom(bytes);
            await handle.flush();
          } finally {
            await handle.close();
          }
        } else {
          try {
            destination = await platformInteractions
                .runTrustedPlatformInteraction(
                  () => fileSaver.saveFile(
                    path,
                    customName: asset.displayName,
                    promptIfUnconfigured: promptIfUnconfigured,
                    isCurrent: () => !cancelled && isCurrent(),
                  ),
                );
            // log-hygiene: ignore DownloadDestinationService reports cancellation.
          } on DownloadCancelled {
            return HermesMediaExportResult.cancelled;
          }
        }
        if (cancelled || !isCurrent()) {
          return HermesMediaExportResult.unconfirmed;
        }
        final output = File(destination);
        final digest = await crypto.sha256.bind(output.openRead()).first;
        if (await output.length() != asset.size ||
            digest.toString() != asset.sha256) {
          return HermesMediaExportResult.unconfirmed;
        }
        if (cancelled || !isCurrent()) {
          return HermesMediaExportResult.unconfirmed;
        }
        onSaved?.call(destination);
        return HermesMediaExportResult.saved;
      },
    );
  }

  Future<T> _observeMediaOperation<T>(
    String operation,
    Future<T> Function() action,
  ) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiHermesChatActionStarted,
      releaseVisible: true,
      fields: {
        'operation': LogValue.token(operation),
        'platform': LogValue.name(defaultTargetPlatform),
      },
    );
    try {
      final result = await action();
      final uncertain = result == HermesMediaExportResult.unconfirmed;
      AppLogger.instance.event(
        uncertain
            ? LogEvents.uiHermesChatActionDegraded
            : LogEvents.uiHermesChatActionOk,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token(operation),
          'platform': LogValue.name(defaultTargetPlatform),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          if (result is HermesMediaExportResult)
            'result': LogValue.name(result),
          if (uncertain)
            'errorCode': LogValue.errorCode(
              AppErrorCode.fileSaveDestinationOutcomeUnknown,
            ),
          if (uncertain)
            'failureCategory': LogValue.errorType(
              StateError('export_unconfirmed'),
            ),
        },
      );
      return result;
    } catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.uiHermesChatActionTimedOut
            : LogEvents.uiHermesChatActionFailed,
        releaseVisible: true,
        fields: {
          ...asyncFailureFields(
            error,
            source: 'hermes_media_picker',
            operation: operation,
            category: 'storage',
          ),
          'operation': LogValue.token(operation),
          'platform': LogValue.name(defaultTargetPlatform),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      rethrow;
    }
  }

  Future<HermesMediaExportResult> _androidExport(
    HermesStoredMedia asset,
    HermesMediaExportMode mode,
    bool Function() isCurrent,
    HermesMediaExportScope scope,
  ) {
    final ui = Completer<HermesMediaExportResult>();
    HermesMediaAndroidExportOperation? operation;
    var cancelled = false;
    runDetachedAction(
      event: LogEvents.storageHermesMediaDegraded,
      action: () async {
        try {
          await vault.withTemporaryFile<void>(
            version: asset.version,
            extension: 'bin',
            onCancel: () {
              cancelled = true;
              operation?.cancel();
            },
            action: (path) async {
              if (cancelled || !isCurrent() || scope.isClosed) {
                if (!ui.isCompleted) {
                  ui.complete(HermesMediaExportResult.cancelled);
                }
                return;
              }
              await platformInteractions.runTrustedPlatformInteraction(
                () async {
                  final current = androidExport!.start(
                    asset: asset,
                    source: path,
                    mode: mode,
                    scope: scope,
                  );
                  operation = current;
                  final result = await current.result;
                  if (!ui.isCompleted) {
                    ui.complete(
                      isCurrent()
                          ? result
                          : HermesMediaExportResult.unconfirmed,
                    );
                  }
                },
              );
              await operation!
                  .settled; // Native handle closure outlives the UI guard.
            },
          );
        } catch (error) {
          if (!ui.isCompleted) ui.complete(HermesMediaExportResult.unconfirmed);
          throw const HermesMediaUnavailableException();
        }
      },
    );
    return ui.future;
  }
}
