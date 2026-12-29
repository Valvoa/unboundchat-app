// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pasteboard/pasteboard.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/local_data/partition_write_admission.dart';
import '../../../../services/file/file_picker_service.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../data/providers/chat_utility_providers.dart';
import '../providers/chat_providers.dart';

/// Owns acquisition for one composer and retains native work through cutover.
/// Results and follow-up reads require the original UI admission after each await.
class ChatAttachmentHandlers {
  ChatAttachmentHandlers({
    required this.ref,
    required this.readFilePicker,
    required this.attachmentOwner,
    required this.captureAdmission,
  });

  final WidgetRef ref;
  final FilePickerService Function() readFilePicker;
  final Object attachmentOwner;
  final bool Function() Function() captureAdmission;

  /// [action] appends the files it refuses to `rejections`; they reach the
  /// composer with the accepted files of the same round.
  Future<void> _acquire(
    Future<List<PickedAttachment>> Function(
      FilePickerService picker,
      bool Function() current,
      List<AttachmentRejection> rejections,
    )
    action,
  ) async {
    final current = captureAdmission();
    if (!current()) return;
    final identity = ref.read(localDataIdentityProvider);
    final owner = PartitionWriteAdmission(
      identity: identity,
      barrier: ref.read(localDataWorkAdmissionBarrierProvider),
    );
    final picker = readFilePicker();
    try {
      await owner.run(() async {
        if (!current()) return;
        final rejections = <AttachmentRejection>[];
        final attachments = await action(picker, current, rejections);
        if (!current() || (attachments.isEmpty && rejections.isEmpty)) return;
        ref
            .read(pendingPasteAttachmentsProvider(attachmentOwner).notifier)
            .deliver(attachments, rejections);
      });
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.chatClipboardPasteDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
      );
    }
  }

  Future<void> pickFilesForEmptyState() =>
      _acquire((picker, current, rejections) async {
        if (!current()) return [];
        return picker.pickAnyFiles(allowMultiple: true, rejections: rejections);
      });

  Future<void> pickImagesForEmptyState() =>
      _acquire((picker, current, rejections) async {
        if (!current()) return [];
        return picker.pickMultipleImages(rejections: rejections);
      });

  Future<void> handleClipboardPaste() => _acquire((
    picker,
    current,
    rejections,
  ) async {
    final clipboard = ref.read(chatClipboardControllerProvider);
    final paths = Platform.isWindows
        ? clipboard.getWindowsFilePathsFromClipboard()
        : await Pasteboard.files();
    if (!current()) return [];
    final attachments = <PickedAttachment>[];
    for (final path in paths) {
      if (!current()) return [];
      final attachment = await picker.createFromFilePath(
        path,
        rejections: rejections,
      );
      if (!current()) return [];
      if (attachment != null) attachments.add(attachment);
    }
    if (attachments.isEmpty) {
      // Apps such as Excel put a bitmap of copied text next to the text; the
      // composer pastes that text itself, so the bitmap is not an attachment.
      final hasText = await clipboard.hasPlainText();
      if (!current() || hasText) return [];
      final bytes = await Pasteboard.image;
      if (!current()) return [];
      if (bytes != null && bytes.isNotEmpty) {
        final attachment = await picker.createFromBytes(
          bytes: bytes,
          mimeType: 'image/png',
        );
        if (!current()) return [];
        if (attachment != null) attachments.add(attachment);
      }
    }
    return attachments;
  });

  Future<void> processDroppedFiles(List<String> paths) =>
      _acquire((picker, current, rejections) async {
        final attachments = <PickedAttachment>[];
        for (final path in paths) {
          if (!current()) return [];
          final attachment = await picker.createFromFilePath(
            path,
            rejections: rejections,
          );
          if (!current()) return [];
          if (attachment != null) attachments.add(attachment);
        }
        return attachments;
      });
}
