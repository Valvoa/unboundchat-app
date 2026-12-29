// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../services/file/file_picker_service.dart'
    show FilePickerService, ImageSource;
import 'package:uuid/uuid.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../core/database/tables.dart' as tables;
import '../../../../core/local_data/local_data_identity.dart';
import '../../data/providers/chat_service_providers.dart';
import '../../data/repositories/attachment_repository.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../controllers/chat_sender.dart';
import '../widgets/missing_attachment_recovery_dialog.dart';
import '../../../../shared/utils/app_overlays.dart';

/// Walks the user through a missing historical attachment: send without it,
/// or pick the file again. Re-attaching is offered only for attachments that
/// never synced: a synced one is restored by sync, and replacing its bytes
/// here would leave other devices with different content under the same id.
Future<void> recoverMissingAttachment({
  required BuildContext context,
  required WidgetRef ref,
  required FilePickerService filePicker,
  required ChatHistoryAttachmentException error,
  required Future<bool> Function(Set<int>) resend,
}) async {
  if (!context.mounted) return;
  final identity = ref.read(localDataIdentityProvider);
  final l10n = AppLocalizations.of(context)!;
  try {
    final repository = ref.read(attachmentRepositoryProvider);
    var canReattach = true;
    for (final id in error.attachmentIds) {
      final row = await repository.getAttachmentById(id);
      if (row == null || row.syncId != null) canReattach = false;
    }
    if (!context.mounted) return;
    final action = await showAppDialog<MissingAttachmentRecoveryAction>(
      context: context,
      builder: (_) => MissingAttachmentRecoveryDialog(
        fileNames: error.fileNames,
        canReattach: canReattach,
      ),
    );
    if (action == null ||
        !context.mounted ||
        ref.read(localDataIdentityProvider) != identity) {
      return;
    }
    if (action == MissingAttachmentRecoveryAction.removeFromRequest) {
      final sent = await resend(error.attachmentIds.toSet());
      if (sent && context.mounted) {
        AppFeedback.info(
          context,
          l10n.missingAttachmentOmitted(error.fileNames.join(', ')),
          placement: ToastPlacement.aboveComposer,
        );
      }
      return;
    }

    if (!canReattach) return;
    for (final id in error.attachmentIds) {
      final row = await repository.getAttachmentById(id);
      if (row == null ||
          !context.mounted ||
          ref.read(localDataIdentityProvider) != identity) {
        return;
      }
      final picked = row.type == tables.AttachmentType.image
          ? await filePicker.pickImage(ImageSource.gallery)
          : (await filePicker.pickDocuments(allowMultiple: false)).firstOrNull;
      if (picked == null ||
          !context.mounted ||
          ref.read(localDataIdentityProvider) != identity) {
        return;
      }
      await repository.replaceAttachmentFile(
        attachmentId: id,
        replacement: picked,
        copyToStorage: (file, messageId) => filePicker.copyToAppStorage(
          file,
          messageId,
          copyOperationId: const Uuid().v4(),
        ),
      );
    }
    if (context.mounted && ref.read(localDataIdentityProvider) == identity) {
      await resend(const {});
    }
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.chatAttachmentPersistDegraded,
      fields: {'phase': LogValue.token('history_recovery')},
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) AppFeedback.error(context, l10n.failedToSend);
  }
}
