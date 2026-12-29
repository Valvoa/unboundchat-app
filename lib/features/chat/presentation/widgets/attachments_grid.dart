// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

import '../../../settings/presentation/widgets/download_location_controls.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/database/database.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/database/tables.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../data/desktop_attachment_actions.dart';
import 'desktop_attachment_menu.dart';
import 'audio_message_player.dart';
import 'chat_image_preview.dart';
import '../../../workspace/presentation/screens/workspace_file_viewer_screen.dart';
import '../../../workspace/data/file_preview_actions.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';

/// Optimized grid for displaying message attachments.
///
/// Uses [ConsumerStatefulWidget] with cached filtered lists to avoid
/// expensive `.where().toList()` calls on every rebuild, which can cause
/// 60–120ms jank during scrolling. Three attachment families are split
/// up-front in [initState] / [didUpdateWidget] and rendered separately:
/// audio players, an image wrap, and a document list. Long-press on any
/// item opens the save/share menu.
class AttachmentsGrid extends ConsumerStatefulWidget {
  final List<Attachment> attachments;
  final bool isUser;
  final void Function(Attachment attachment)? onTapImage;

  const AttachmentsGrid({
    super.key,
    required this.attachments,
    required this.isUser,
    this.onTapImage,
  });

  @override
  ConsumerState<AttachmentsGrid> createState() => _AttachmentsGridState();
}

class _AttachmentsGridState extends ConsumerState<AttachmentsGrid> {
  // Cached filtered lists - only recalculated when attachments change
  late List<Attachment> _images;
  late List<Attachment> _documents;
  late List<Attachment> _audioFiles;

  @override
  void initState() {
    super.initState();
    _updateFilteredLists();
  }

  @override
  void didUpdateWidget(AttachmentsGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Only recalculate if attachments actually changed
    if (!listEquals(widget.attachments, oldWidget.attachments)) {
      _updateFilteredLists();
    }
  }

  void _updateFilteredLists() {
    _images = widget.attachments
        .where((a) => a.type == AttachmentType.image)
        .toList();
    _documents = widget.attachments
        .where((a) => a.type == AttachmentType.document)
        .toList();
    _audioFiles = widget.attachments
        .where((a) => a.type == AttachmentType.audio)
        .toList();
  }

  void _openAttachment(BuildContext context, Attachment attachment) {
    Navigator.of(context).push<void>(
      platformPageRoute(
        builder: (_) => LocalFileViewerScreen(
          path: attachment.filePath,
          name: attachment.fileName,
          mimeType: attachment.mimeType,
        ),
      ),
    );
  }

  Future<void> _showAttachmentMenu(
    BuildContext context,
    Attachment attachment,
    Offset position,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final colorScheme = Theme.of(context).colorScheme;
    final shareControlKey = GlobalKey();
    Rect? shareOrigin;

    final result = await showAppMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx + 1,
        position.dy + 1,
      ),
      items: [
        PopupMenuItem(
          value: 'save',
          child: Row(
            children: [
              Icon(AppIcons.saveAlt, size: 20, color: colorScheme.primary),
              const SizedBox(width: 12),
              Text(l10n.saveToDevice),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'share',
          onTap: () {
            final box =
                shareControlKey.currentContext!.findRenderObject()!
                    as RenderBox;
            shareOrigin = box.localToGlobal(Offset.zero) & box.size;
          },
          // showAppMenu renders this child rather than the PopupMenuItem.
          child: Row(
            key: shareControlKey,
            children: [
              Icon(AppIcons.share, size: 20, color: colorScheme.primary),
              const SizedBox(width: 12),
              Text(l10n.share),
            ],
          ),
        ),
      ],
    );

    if (result == null || !context.mounted) return;

    if (result == 'save') {
      await _saveAttachment(context, attachment);
    } else if (result == 'share') {
      await _shareAttachment(context, attachment, shareOrigin!);
    }
  }

  Future<void> _saveAttachment(
    BuildContext context,
    Attachment attachment,
  ) async {
    final l10n = AppLocalizations.of(context)!;

    try {
      final actions = ref.read(filePreviewActionsProvider);
      final bytes = await actions.readLocal(attachment.filePath);
      final savePath = await actions.save(
        bytes: bytes,
        name: attachment.fileName,
        mimeType: attachment.mimeType,
        dialogTitle: l10n.saveToDevice,
      );
      if (savePath == null) return;

      if (context.mounted) {
        AppFeedback.success(
          context,
          l10n.fileSaved,
          placement: ToastPlacement.aboveComposer,
        );
      }
    } catch (error, stackTrace) {
      if (error is DownloadCancelled) return;
      AppLogger.instance.event(
        LogEvents.chatAttachmentSaveFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (context.mounted) {
        if (showDownloadLocationError(context, ref, error)) return;
        if (filePreviewSaveOutcomeUnknown(error)) {
          AppFeedback.warning(context, l10n.fileSaveUnconfirmed);
        } else {
          AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
        }
      }
    }
  }

  Future<void> _shareAttachment(
    BuildContext context,
    Attachment attachment,
    Rect origin,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    try {
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(attachment.filePath)],
          sharePositionOrigin: origin,
        ),
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatAttachmentShareFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (context.mounted) {
        AppFeedback.error(context, l10n.failedToShare(l10n.unknownError));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Use cached filtered lists instead of computing on every build
    final images = _images;
    final documents = _documents;
    final audioFiles = _audioFiles;

    return Column(
      crossAxisAlignment: widget.isUser
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: [
        // Audio players (for voice messages)
        if (audioFiles.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(bottom: 4),
            child: Column(
              crossAxisAlignment: widget.isUser
                  ? CrossAxisAlignment.end
                  : CrossAxisAlignment.start,
              children: audioFiles.map((attachment) {
                return Builder(
                  key: ValueKey((
                    attachment.id,
                    attachment.filePath,
                    attachment.fileSize,
                  )),
                  builder: (attachmentContext) => Semantics(
                    label: attachment.fileName,
                    container: true,
                    explicitChildNodes: true,
                    onLongPress: () {
                      final box =
                          attachmentContext.findRenderObject()! as RenderBox;
                      _showAttachmentMenu(
                        context,
                        attachment,
                        box.localToGlobal(box.size.center(Offset.zero)),
                      );
                    },
                    child: GestureDetector(
                      excludeFromSemantics: true,
                      onLongPressStart: (details) => _showAttachmentMenu(
                        context,
                        attachment,
                        details.globalPosition,
                      ),
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 2),
                        decoration: BoxDecoration(
                          color: widget.isUser
                              ? context.chroma.accentContainer
                              : context.chroma.surfaceRaised,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: AudioMessagePlayer(
                          filePath: attachment.filePath,
                          isUserMessage: widget.isUser,
                        ),
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        // Image grid
        if (images.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(bottom: 4),
            child: Wrap(
              spacing: 4,
              runSpacing: 4,
              children: images.map((attachment) {
                void openImage() => widget.onTapImage != null
                    ? widget.onTapImage!(attachment)
                    : _openAttachment(context, attachment);

                return DesktopAttachmentMenu(
                  onSave: () => ref
                      .read(desktopAttachmentActionsProvider)
                      .saveLocal(attachment.filePath, attachment.fileName),
                  onOpen: (_) => openImage(),
                  readImage: attachment.type == AttachmentType.image
                      ? () => ref
                            .read(desktopAttachmentActionsProvider)
                            .readLocal(attachment.filePath)
                      : null,
                  child: Semantics(
                    label: attachment.fileName,
                    button: true,
                    excludeSemantics: true,
                    onTap: openImage,
                    child: GestureDetector(
                      excludeFromSemantics: true,
                      onTap: openImage,
                      onLongPressStart: (details) => _showAttachmentMenu(
                        context,
                        attachment,
                        details.globalPosition,
                      ),
                      child: images.length == 1
                          ? ChatImagePreview(
                              provider: FileImage(File(attachment.filePath)),
                              cacheKey: attachment.filePath,
                              placeholder: Container(
                                width: ChatImagePreview.maxWidth,
                                height: ChatImagePreview.maxWidth * 3 / 4,
                                color: context.chroma.surfaceRaised,
                                child: Center(
                                  child: SizedBox(
                                    width: 24,
                                    height: 24,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: context.chroma.accent,
                                    ),
                                  ),
                                ),
                              ),
                              errorBuilder: (_, error, _) {
                                AppLogger.instance.event(
                                  LogEvents.chatImageRenderDegraded,
                                  fields: {
                                    'entityKind': LogValue.token(
                                      'attachments_grid',
                                    ),
                                    'errorRuntimeType': LogValue.errorType(
                                      error,
                                    ),
                                    'errorCode': LogValue.errorCode(
                                      AppErrorCode.imageRenderFailed,
                                    ),
                                  },
                                  error: error,
                                );
                                return Container(
                                  width: 100,
                                  height: 100,
                                  color: context.chroma.surfaceRaised,
                                  child: Icon(
                                    AppIcons.brokenImage,
                                    color: context.chroma.textTertiary,
                                  ),
                                );
                              },
                            )
                          : ClipRRect(
                              borderRadius: AppRadius.rM,
                              child: Image.file(
                                File(attachment.filePath),
                                width: 100,
                                height: 100,
                                fit: BoxFit.cover,
                                // Limit decoded image size for memory efficiency
                                cacheWidth: 400,
                                // Show placeholder while image is loading/decoding
                                frameBuilder:
                                    (
                                      context,
                                      child,
                                      frame,
                                      wasSynchronouslyLoaded,
                                    ) {
                                      if (wasSynchronouslyLoaded ||
                                          frame != null) {
                                        return child;
                                      }
                                      return Container(
                                        width: 100,
                                        height: 100,
                                        color: context.chroma.surfaceRaised,
                                        child: Center(
                                          child: SizedBox(
                                            width: 24,
                                            height: 24,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                              color: context.chroma.accent,
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                errorBuilder: (_, error, _) {
                                  AppLogger.instance.event(
                                    LogEvents.chatImageRenderDegraded,
                                    fields: {
                                      'entityKind': LogValue.token(
                                        'attachments_grid',
                                      ),
                                      'errorRuntimeType': LogValue.errorType(
                                        error,
                                      ),
                                      'errorCode': LogValue.errorCode(
                                        AppErrorCode.imageRenderFailed,
                                      ),
                                    },
                                    error: error,
                                  );
                                  return Container(
                                    width: 100,
                                    height: 100,
                                    color: context.chroma.surfaceRaised,
                                    child: Icon(
                                      AppIcons.brokenImage,
                                      color: context.chroma.textTertiary,
                                    ),
                                  );
                                },
                              ),
                            ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        // Document list
        if (documents.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(bottom: 4),
            child: Column(
              crossAxisAlignment: widget.isUser
                  ? CrossAxisAlignment.end
                  : CrossAxisAlignment.start,
              children: documents.map((attachment) {
                return DesktopAttachmentMenu(
                  childOwnsFocus: true,
                  onSave: () => ref
                      .read(desktopAttachmentActionsProvider)
                      .saveLocal(attachment.filePath, attachment.fileName),
                  onOpen: (_) => _openAttachment(context, attachment),
                  readImage: attachment.type == AttachmentType.image
                      ? () => ref
                            .read(desktopAttachmentActionsProvider)
                            .readLocal(attachment.filePath)
                      : null,
                  child: Semantics(
                    label: attachment.fileName,
                    button: true,
                    excludeSemantics: true,
                    onTap: () => _openAttachment(context, attachment),
                    child: GestureDetector(
                      excludeFromSemantics: true,
                      onLongPressStart: (details) => _showAttachmentMenu(
                        context,
                        attachment,
                        details.globalPosition,
                      ),
                      child: Interactive(
                        style: InteractiveStyle.pill,
                        borderRadius: AppRadius.rM,
                        onTap: () => _openAttachment(context, attachment),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minHeight: AppLayout.hitTarget - 2 * AppSpacing.s,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _getDocumentIcon(attachment.fileName),
                                size: 20,
                                color: context.chroma.accentInk,
                              ),
                              const SizedBox(width: AppSpacing.s),
                              Flexible(
                                child: Text(
                                  attachment.fileName,
                                  style: AppTypography.controlLabel.copyWith(
                                    color: context.chroma.textSecondary,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
      ],
    );
  }

  IconData _getDocumentIcon(String fileName) {
    final ext = fileName.split('.').last.toLowerCase();
    switch (ext) {
      case 'pdf':
        return AppIcons.picturePdf;
      case 'doc':
      case 'docx':
        return AppIcons.description;
      case 'txt':
      case 'md':
        return AppIcons.textSnippet;
      case 'csv':
        return AppIcons.tableChart;
      case 'json':
      case 'xml':
        return AppIcons.code;
      default:
        return AppIcons.insertDriveFile;
    }
  }
}
