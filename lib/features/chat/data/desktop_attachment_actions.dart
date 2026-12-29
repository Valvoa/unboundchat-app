// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:super_clipboard/super_clipboard.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/file/download_destination_service.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../workspace/data/file_preview_actions.dart';

final desktopAttachmentActionsProvider = Provider<DesktopAttachmentActions>((
  ref,
) {
  ref.watch(localDataIdentityProvider);
  return DesktopAttachmentActions(ref);
});

final desktopImageClipboardWriterProvider =
    Provider<Future<void> Function(Uint8List)>(
      (ref) => (png) async {
        final clipboard = SystemClipboard.instance;
        if (clipboard == null) throw StateError('clipboard_unavailable');
        final item = DataWriterItem();
        item.add(Formats.png(png));
        await clipboard.write([item]);
      },
    );

final desktopFolderOpenerProvider = Provider<Future<bool> Function(Uri)>(
  (ref) =>
      (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
);

/// A native export which could not prove the selected copy was saved.
final class DesktopAttachmentSaveUnconfirmed
    with LoggableError
    implements Exception {
  const DesktopAttachmentSaveUnconfirmed();
  @override
  String get errorCode => AppErrorCode.fileSaveDestinationOutcomeUnknown;
  @override
  Map<String, LogValue> get fields => const {};
}

/// Desktop attachment operations share the existing destination and clipboard
/// implementations. Paths and image bytes never enter diagnostic fields.
class DesktopAttachmentActions {
  DesktopAttachmentActions(this.ref);
  final Ref ref;
  static int _nextOperation = 0;

  Future<String?> saveLocal(String path, String name) => ref
      .read(downloadDestinationServiceProvider)
      .saveFile(
        File(path),
        name: name,
        promptIfUnconfigured: true,
        isCurrent: () => ref.mounted,
      );

  Future<Uint8List> readLocal(String path) =>
      ref.read(filePreviewActionsProvider).readLocal(path);

  /// Clipboard consumers expect PNG even when the attachment is JPEG or WebP.
  Future<bool> copyImage(
    Uint8List bytes, {
    required bool Function() isCurrent,
  }) async {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      try {
        final png = await frame.image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        if (png == null) throw StateError('image_encoding_unavailable');
        if (!ref.mounted || !isCurrent()) return false;
        await bounded(
          ref.read(desktopImageClipboardWriterProvider)(
            png.buffer.asUint8List(),
          ),
          within: InteractionBudgets.network,
          onTimeout: LogEvents.chatAttachmentActionTimedOut,
        );
        return true;
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }

  String folderOf(String path) => p.dirname(path);

  /// No file-reveal helper exists; use the OS folder handler as approved.
  Future<void> showInFolder(String path) async {
    final opened = await bounded(
      ref.read(desktopFolderOpenerProvider)(Uri.directory(folderOf(path))),
      within: InteractionBudgets.network,
      onTimeout: LogEvents.chatAttachmentActionTimedOut,
    );
    if (!opened) throw StateError('folder_handler_unavailable');
  }

  Future<T> observe<T>(String operation, Future<T> Function() action) async {
    final id = ++_nextOperation;
    final watch = Stopwatch()..start();
    Map<String, LogValue> fields() => {
      'operation': LogValue.token(operation),
      'operationId': LogValue.count(id),
      'elapsedMs': LogValue.elapsed(watch.elapsed),
    };
    AppLogger.instance.event(
      LogEvents.chatAttachmentActionStarted,
      fields: fields(),
    );
    try {
      final result = await action();
      AppLogger.instance.event(
        (result == null && (operation == 'save' || operation == 'menu')) ||
                result == false
            ? LogEvents.chatAttachmentActionCancelled
            : LogEvents.chatAttachmentActionOk,
        fields: fields(),
      );
      return result;
    } catch (error) {
      AppLogger.instance.event(
        diagnosedFailureIsTimedOut(error)
            ? LogEvents.chatAttachmentActionTimedOut
            : LogEvents.chatAttachmentActionFailed,
        fields: {
          ...fields(),
          ...asyncFailureFields(
            error,
            source: 'desktop_attachment',
            operation: operation,
            category: 'storage',
          ),
        },
      );
      rethrow;
    }
  }
}
