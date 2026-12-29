// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';
import 'package:mime/mime.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/utils/guarded_action.dart';
import 'package:unboundchat/shared/widgets/full_screen_image_view.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import '../../../../../../../core/errors/exceptions.dart';
import '../../../../../../../services/logging/app_logger.dart';
import '../../../../../../../services/logging/log_fields.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../../../../../domain/ui_blocks/types/gallery/gallery.dart';
import '../../../assistant_remote_image.dart';
import '../../../../../../workspace/data/file_preview_actions.dart';

/// Opens a selected image using Markdown's consent step and the E8 viewer.
void openUiMediaImages(
  BuildContext context,
  List<UiGalleryImage> images, {
  int initialIndex = 0,
  bool openViewer = true,
  void Function(int, Uint8List)? onLoaded,
  Map<int, Uint8List> loadedImages = const {},
}) {
  showAppDialog<void>(
    context: context,
    builder: (_) => _GalleryPicker(
      images: images,
      initialIndex: initialIndex,
      owner: context,
      onLoaded: onLoaded,
      openViewer: openViewer,
      loadedImages: loadedImages,
    ),
  );
}

/// Reuses the existing decoded-image viewer, including its Save/Share controls.
void openUiMediaViewer(
  BuildContext context,
  UiGalleryImage image,
  Uint8List bytes,
) {
  Navigator.of(context).push(
    FullScreenImageView.route(
      context: context,
      image: MemoryImage(bytes),
      onImageError: (error, stack) {
        AppLogger.instance.event(
          LogEvents.uiImageRenderDegraded,
          fields: {
            'entityKind': LogValue.token('full_screen_image_view'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
          },
          error: error,
        );
      },
      semanticLabel: image.caption ?? AppLocalizations.of(context)!.gallery,
      onSave: () => _exportImage(context, bytes, false),
      onShare: () => _exportImage(context, bytes, true),
    ),
  );
}

/// A large lead tile and two smaller tiles, without automatic image requests.
class UiGallery extends StatefulWidget {
  const UiGallery({super.key, required this.block});
  final UiGalleryBlock block;
  @override
  State<UiGallery> createState() => _UiGalleryState();
}

class _UiGalleryState extends State<UiGallery> {
  final _loaded = <int, Uint8List>{};
  UiGalleryBlock get block => widget.block;
  void _open(BuildContext context, int index) {
    openUiMediaImages(
      context,
      block.images,
      initialIndex: index,
      loadedImages: _loaded,
      onLoaded: (index, bytes) {
        if (mounted) setState(() => _loaded[index] = bytes);
      },
    );
  }

  Widget _tile(BuildContext context, int index, {int more = 0}) {
    final image = block.images[index];
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      button: true,
      image: true,
      label:
          '${image.caption ?? l10n.gallery} ${index + 1} / ${block.images.length}',
      child: Material(
        color: context.chroma.surfaceRaised,
        borderRadius: AppRadius.rS,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('gallery-$index'),
          onTap: () => _open(context, more > 0 ? index + 1 : index),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_loaded[index] case final bytes?)
                Image.memory(
                  bytes,
                  fit: BoxFit.cover,
                  excludeFromSemantics: true,
                  errorBuilder: (_, error, stack) {
                    AppLogger.instance.event(
                      LogEvents.chatImageRenderDegraded,
                      fields: {
                        'entityKind': LogValue.token('ui_gallery'),
                        'errorRuntimeType': LogValue.errorType(error),
                        'errorCode': LogValue.errorCode(
                          AppErrorCode.imageRenderFailed,
                        ),
                      },
                      error: error,
                    );
                    return Icon(
                      Icons.broken_image_outlined,
                      color: context.chroma.danger,
                    );
                  },
                )
              else
                Center(
                  child: Icon(
                    Icons.image_outlined,
                    color: context.chroma.textTertiary,
                  ),
                ),
              if (image.caption != null || more > 0)
                Align(
                  alignment: AlignmentDirectional.bottomStart,
                  child: Container(
                    width: double.infinity,
                    color: context.chroma.surface.withValues(alpha: 0.9),
                    padding: const EdgeInsets.all(AppSpacing.xs),
                    child: Text(
                      more > 0 ? '+$more' : image.caption!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: more > 0
                          ? AppTypography.screenTitle
                          : AppTypography.supporting,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => UiBlockShell(
    title: block.title,
    padding: const EdgeInsets.all(AppSpacing.xs),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final height = MediaQuery.textScalerOf(context).scale(172);
        return SizedBox(
          height: height,
          child: Row(
            children: [
              Expanded(
                flex: 2,
                child: SizedBox.expand(child: _tile(context, 0)),
              ),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                child: Column(
                  children: [
                    Expanded(child: SizedBox.expand(child: _tile(context, 1))),
                    if (block.images.length > 2) ...[
                      const SizedBox(height: AppSpacing.xs),
                      Expanded(
                        child: SizedBox.expand(
                          child: _tile(
                            context,
                            2,
                            more: block.images.length - 3,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}

/// The same tap-to-load placeholder as Markdown. Paging reaches every image.
class _GalleryPicker extends StatefulWidget {
  const _GalleryPicker({
    required this.images,
    required this.initialIndex,
    required this.owner,
    this.onLoaded,
    this.openViewer = true,
    this.loadedImages = const {},
  });
  final Map<int, Uint8List> loadedImages;
  final List<UiGalleryImage> images;
  final int initialIndex;
  final BuildContext owner;
  final bool openViewer;
  final void Function(int, Uint8List)? onLoaded;
  @override
  State<_GalleryPicker> createState() => _GalleryPickerState();
}

class _GalleryPickerState extends State<_GalleryPicker> {
  late int _index = widget.initialIndex;
  late final _loaded = Map<int, Uint8List>.of(widget.loadedImages);
  @override
  Widget build(BuildContext context) {
    final image = widget.images[_index];
    final l10n = AppLocalizations.of(context)!;
    return Dialog(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                image.caption ?? l10n.gallery,
                style: AppTypography.rowTitle,
              ),
              const SizedBox(height: AppSpacing.m),
              if (_loaded[_index] case final bytes?)
                Semantics(
                  button: true,
                  label: image.caption ?? l10n.gallery,
                  child: InkWell(
                    onTap: () => openUiMediaViewer(context, image, bytes),
                    child: Image.memory(
                      bytes,
                      width: 240,
                      height: 240,
                      fit: BoxFit.contain,
                      excludeFromSemantics: true,
                    ),
                  ),
                )
              else
                AssistantRemoteImage(
                  key: ValueKey(image.url),
                  imageUrl: image.url,
                  placeholderWidth: 240,
                  placeholderHeight: 240,
                  onLoaded: (bytes) {
                    widget.onLoaded?.call(_index, bytes);
                    final owner = widget.owner;
                    if (widget.openViewer) {
                      setState(() => _loaded[_index] = bytes);
                      // Keep paging below the decoded-image viewer so Back,
                      // Save and Share cannot strand the remaining images.
                      if (owner.mounted) {
                        openUiMediaViewer(owner, image, bytes);
                      }
                    } else {
                      Navigator.of(context).pop();
                    }
                  },
                ),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  IconButton(
                    key: const ValueKey('gallery-previous'),
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).previousPageTooltip,
                    onPressed: _index == 0
                        ? null
                        : () => setState(() => _index--),
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Text(
                    '${_index + 1} / ${widget.images.length}',
                    style: AppTypography.mono,
                  ),
                  IconButton(
                    key: const ValueKey('gallery-next'),
                    tooltip: MaterialLocalizations.of(context).nextPageTooltip,
                    onPressed: _index == widget.images.length - 1
                        ? null
                        : () => setState(() => _index++),
                    icon: const Icon(Icons.chevron_right),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(l10n.close),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

void _exportImage(BuildContext context, Uint8List bytes, bool share) {
  // Capture the live parent before closing the viewer, just like attachments.
  if (!context.mounted) return;
  final navigator = Navigator.of(context);
  final parent = context;
  final container = ProviderScope.containerOf(context);
  final actions = container.read(filePreviewActionsProvider);
  final box = context.findRenderObject() as RenderBox;
  final origin = box.localToGlobal(Offset.zero) & box.size;
  navigator.pop();
  unawaited(
    runGuardedAction<void>(
      parent,
      event: share
          ? LogEvents.chatAttachmentShareFailed
          : LogEvents.chatAttachmentSaveFailed,
      failureMessage: (l10n) => share
          ? l10n.failedToShare(l10n.unknownError)
          : l10n.failedToSave(l10n.unknownError),
      action: () async {
        // The guarded loader already decoded these bytes. Use their true MIME.
        final mime = lookupMimeType('image', headerBytes: bytes) ?? 'image/png';
        final extension = extensionFromMime(mime);
        final name = 'image.$extension';
        if (share) {
          await actions.share(
            bytes: bytes,
            name: name,
            mimeType: mime,
            origin: origin,
          );
        } else {
          await actions.save(
            bytes: bytes,
            name: name,
            mimeType: mime,
            dialogTitle: AppLocalizations.of(parent)!.saveToDevice,
          );
        }
      },
    ),
  );
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiGallery(block: args.block as UiGalleryBlock);
