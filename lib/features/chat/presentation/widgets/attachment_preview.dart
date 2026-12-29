// SPDX-License-Identifier: MIT
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../services/file/attachment_capabilities.dart';
import '../../../../services/file/file_picker_service.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/composer/media_draft_tray.dart';
import '../../../models/data/repositories/model_repository.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

class AttachmentPreview extends ConsumerWidget {
  final List<PickedAttachment> attachments;
  final void Function(PickedAttachment attachment) onRemove;

  const AttachmentPreview({
    super.key,
    required this.attachments,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (attachments.isEmpty) return const SizedBox.shrink();

    final selectedModel = ref.watch(selectedModelProvider);

    return SizedBox(
      height: mediaDraftTileExtent + 2 * (AppSpacing.xs + AppSpacing.s),
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s,
          vertical: AppSpacing.s,
        ),
        scrollDirection: Axis.horizontal,
        itemCount: attachments.length,
        separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.xs),
        itemBuilder: (context, index) {
          final attachment = attachments[index];
          final isCompatible = AttachmentCapabilities.isAttachmentCompatible(
            attachment,
            selectedModel,
          );
          return MediaDraftEntrance(
            key: ValueKey(attachment.path),
            child: _AttachmentThumbnail(
              attachment: attachment,
              onRemove: () => onRemove(attachment),
              isCompatible: isCompatible,
            ),
          );
        },
      ),
    );
  }
}

class _AttachmentThumbnail extends StatelessWidget {
  final PickedAttachment attachment;
  final VoidCallback onRemove;
  final bool isCompatible;

  const _AttachmentThumbnail({
    required this.attachment,
    required this.onRemove,
    this.isCompatible = true,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    // Keep the badge and its whole hit box inside the scrollable tile. The
    // clear rim lets it overlap the thumbnail without clipping or dead taps.
    return SizedBox.square(
      dimension: mediaDraftTileExtent + 2 * AppSpacing.xs,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Padding(
            padding: const EdgeInsets.all(AppSpacing.xs),
            child: Container(
              width: mediaDraftTileExtent,
              height: mediaDraftTileExtent,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.button),
                border: Border.all(
                  color: isCompatible
                      ? context.chroma.borderStrong
                      : context.chroma.warning.withValues(alpha: 0.6),
                  width: isCompatible ? 1 : 2,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: attachment.isImage
                  ? _buildImagePreview()
                  : _buildDocumentPreview(context),
            ),
          ),
          PositionedDirectional(
            top: 0,
            end: 0,
            child: Semantics(
              button: true,
              label: '${l10n.cancel}: ${attachment.name}',
              child: InkResponse(
                key: ValueKey('attachment-remove-${attachment.path}'),
                onTap: onRemove,
                radius: AppSpacing.xl,
                child: SizedBox.square(
                  dimension: AppLayout.hitTarget,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      PositionedDirectional(
                        top: 0,
                        end: 0,
                        child: Container(
                          width: 20,
                          height: 20,
                          decoration: BoxDecoration(
                            color: context.chroma.dangerContainer,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: context.chroma.danger.withValues(
                                alpha: 0.45,
                              ),
                            ),
                          ),
                          child: Icon(
                            AppIcons.close,
                            size: 12,
                            color: context.chroma.danger,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (!isCompatible)
            PositionedDirectional(
              bottom: 0,
              start: 0,
              child: Tooltip(
                message:
                    AppLocalizations.of(context)?.fileNotSupportedByModel ??
                    'Not supported by current model',
                child: Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    color: context.chroma.warning,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: context.chroma.canvas,
                      width: 1.5,
                    ),
                  ),
                  child: const Icon(
                    AppIcons.warning,
                    size: 12,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildImagePreview() {
    return Image.file(
      File(attachment.path),
      fit: BoxFit.cover,
      width: 80,
      height: 80,
      errorBuilder: (context, error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.chatImageRenderDegraded,
          fields: {
            'entityKind': LogValue.token('attachment_preview'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
          },
          error: error,
        );

        return Container(
          color: context.chroma.surfaceRaised,
          child: Icon(AppIcons.brokenImage, color: context.chroma.textTertiary),
        );
      },
    );
  }

  Widget _buildDocumentPreview(BuildContext context) {
    final extension = attachment.name.split('.').last.toUpperCase();

    return Container(
      color: context.chroma.surfaceRaised,
      child: Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                _getDocumentIcon(extension),
                size: 28,
                color: isCompatible
                    ? context.chroma.accentInk
                    : context.chroma.warning,
              ),
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  extension,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                    color: context.chroma.textSecondary,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                attachment.formattedSize,
                style: TextStyle(
                  fontSize: 9,
                  color: context.chroma.textTertiary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  IconData _getDocumentIcon(String extension) {
    switch (extension) {
      case 'PDF':
        return AppIcons.picturePdf;
      case 'DOC':
      case 'DOCX':
        return AppIcons.description;
      case 'TXT':
      case 'MD':
        return AppIcons.textSnippet;
      case 'CSV':
        return AppIcons.tableChart;
      case 'JSON':
      case 'XML':
        return AppIcons.code;
      default:
        return AppIcons.insertDriveFile;
    }
  }
}

/// Full-screen attachment list dialog with remove capability.
class AttachmentListDialog extends StatelessWidget {
  final List<PickedAttachment> attachments;
  final void Function(PickedAttachment attachment) onRemove;

  const AttachmentListDialog({
    super.key,
    required this.attachments,
    required this.onRemove,
  });

  static Future<void> show(
    BuildContext context, {
    required List<PickedAttachment> attachments,
    required void Function(PickedAttachment attachment) onRemove,
  }) {
    return showAppDialog(
      context: context,
      builder: (context) =>
          AttachmentListDialog(attachments: attachments, onRemove: onRemove),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.attachmentsWithCount(attachments.length),
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: context.chroma.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          SizedBox(
            width: 320,
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: attachments.length,
              itemBuilder: (context, index) {
                final attachment = attachments[index];
                return ListTile(
                  leading: attachment.isImage
                      ? ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: Image.file(
                            File(attachment.path),
                            width: 44,
                            height: 44,
                            fit: BoxFit.cover,
                          ),
                        )
                      : Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: context.chroma.surfaceRaised,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: context.chroma.borderSubtle,
                            ),
                          ),
                          child: Icon(
                            AppIcons.insertDriveFile,
                            color: context.chroma.accent,
                          ),
                        ),
                  title: Text(
                    attachment.name,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: context.chroma.textPrimary),
                  ),
                  subtitle: Text(
                    attachment.formattedSize,
                    style: TextStyle(color: context.chroma.textTertiary),
                  ),
                  trailing: IconButton(
                    icon: Icon(AppIcons.delete, color: context.chroma.danger),
                    onPressed: () => onRemove(attachment),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(
                l10n.close,
                style: TextStyle(
                  color: context.chroma.textSecondary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
