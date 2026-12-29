// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:mime/mime.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../settings/presentation/widgets/download_location_controls.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/widgets/app_surface.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../data/providers/chat_utility_providers.dart';
import '../../../workspace/data/file_preview_actions.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../data/repositories/attachment_repository.dart';

/// Provider to fetch all images for a conversation
final conversationImagesProvider = FutureProvider.family<List<Attachment>, int>(
  (ref, conversationId) async {
    final repo = ref.watch(attachmentRepositoryProvider);
    return repo.getImagesForConversation(conversationId);
  },
);

class ImageGalleryScreen extends ConsumerWidget {
  final int conversationId;
  final int? initialIndex;
  final ImageProvider<Object> Function(Attachment)? thumbnailProvider;

  const ImageGalleryScreen({
    super.key,
    required this.conversationId,
    this.initialIndex,
    this.thumbnailProvider,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final imagesAsync = ref.watch(conversationImagesProvider(conversationId));
    final l10n = AppLocalizations.of(context)!;
    return AppCanvas(
      tone: AppCanvasTone.atmospheric,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: context.chroma.chrome,
          foregroundColor: context.chroma.textPrimary,
          surfaceTintColor: Colors.transparent,
          title: Text(l10n.gallery),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(1),
            child: Container(height: 1, color: context.chroma.borderSubtle),
          ),
        ),
        body: imagesAsync.view(
          data: (images) {
            if (images.isEmpty) {
              return _GalleryEmptyState(label: l10n.noImagesInConversation);
            }
            return _GalleryPage(
              images: images,
              initialIndex: initialIndex,
              buildGrid: (onOpen) => _showGridView(context, images, onOpen),
            );
          },
          loading: () => Center(
            child: CircularProgressIndicator(color: context.chroma.accent),
          ),
          event: LogEvents.chatImageGalleryLoadFailed,
          style: AsyncErrorStyle.panel,
          onRetry: () =>
              ref.invalidate(conversationImagesProvider(conversationId)),
        ),
      ),
    );
  }

  Widget _galleryFrame(
    BuildContext context,
    Widget child,
    int? frame,
    bool wasSynchronouslyLoaded,
  ) {
    if (frame != null || wasSynchronouslyLoaded) return child;
    return CustomPaint(
      painter: _GalleryLoadingStripes(
        background: context.chroma.surface,
        stripe: context.chroma.surfaceRaised,
      ),
      child: child,
    );
  }

  Widget _galleryError(BuildContext context, Object error, StackTrace? stack) {
    AppLogger.instance.event(
      LogEvents.chatImageRenderDegraded,
      fields: {
        'entityKind': LogValue.token('image_gallery_thumbnail'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
      },
      error: error,
    );
    return ColoredBox(
      color: context.chroma.surfaceRaised,
      child: Icon(AppIcons.brokenImage, color: context.chroma.danger),
    );
  }

  Widget _showGridView(
    BuildContext context,
    List<Attachment> images,
    ValueChanged<int> onOpen,
  ) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 960),
      child: LayoutBuilder(
        builder: (context, constraints) => GridView.builder(
          padding: const EdgeInsets.all(AppSpacing.s),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount:
                ((constraints.maxWidth - 2 * AppSpacing.s + 6) / 146)
                    .floor()
                    .clamp(1, 6),
            mainAxisSpacing: 6,
            crossAxisSpacing: 6,
          ),
          itemCount: images.length,
          itemBuilder: (context, index) => _GalleryTile(
            fileName: images[index].fileName,
            image: switch (thumbnailProvider?.call(images[index])) {
              final ImageProvider provider => Image(
                image: provider,
                fit: BoxFit.cover,
                frameBuilder: _galleryFrame,
                errorBuilder: _galleryError,
              ),
              null => LayoutBuilder(
                builder: (context, constraints) {
                  final dpr = MediaQuery.devicePixelRatioOf(context);
                  return Image(
                    // Bound decoded pixels to the tile, preserving aspect
                    // before the existing cover crop is applied.
                    image: ResizeImage(
                      FileImage(File(images[index].filePath)),
                      width: math.max(1, (constraints.maxWidth * dpr).ceil()),
                      height: math.max(1, (constraints.maxHeight * dpr).ceil()),
                      policy: ResizeImagePolicy.fit,
                    ),
                    fit: BoxFit.cover,
                    frameBuilder: _galleryFrame,
                    errorBuilder: _galleryError,
                  );
                },
              ),
            },
            onTap: () => onOpen(index),
          ),
        ),
      ),
    ),
  );
}

class _GalleryLoadingStripes extends CustomPainter {
  const _GalleryLoadingStripes({
    required this.background,
    required this.stripe,
  });

  final Color background;
  final Color stripe;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = background);
    final paint = Paint()
      ..color = stripe
      ..strokeWidth = 5;
    for (var x = -size.height; x < size.width; x += 10) {
      canvas.drawLine(
        Offset(x, 0),
        Offset(x + size.height, size.height),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_GalleryLoadingStripes oldDelegate) =>
      background != oldDelegate.background || stripe != oldDelegate.stripe;
}

class _GalleryPage extends StatefulWidget {
  const _GalleryPage({
    required this.images,
    required this.initialIndex,
    required this.buildGrid,
  });

  final List<Attachment> images;
  final int? initialIndex;
  final Widget Function(ValueChanged<int>) buildGrid;

  @override
  State<_GalleryPage> createState() => _GalleryPageState();
}

class _GalleryPageState extends State<_GalleryPage> {
  int? _selectedIndex;

  @override
  void initState() {
    super.initState();
    _selectedIndex = widget.initialIndex;
  }

  @override
  Widget build(BuildContext context) {
    final selectedIndex = _selectedIndex;
    return ColoredBox(
      key: const ValueKey('gallery-media-well'),
      color: selectedIndex == null ? context.chroma.canvas : Colors.black,
      child: selectedIndex == null
          ? widget.buildGrid((index) => setState(() => _selectedIndex = index))
          : Stack(
              children: [
                _ImagePageView(
                  images: widget.images,
                  initialIndex: selectedIndex.clamp(
                    0,
                    widget.images.length - 1,
                  ),
                ),
                PositionedDirectional(
                  top: AppSpacing.s,
                  end: AppSpacing.s,
                  child: IconButton(
                    onPressed: () => setState(() => _selectedIndex = null),
                    tooltip: AppLocalizations.of(context)!.gridView,
                    icon: const Icon(AppIcons.gridView),
                    color: Colors.white,
                  ),
                ),
              ],
            ),
    );
  }
}

class _GalleryTile extends StatefulWidget {
  const _GalleryTile({
    required this.fileName,
    required this.image,
    required this.onTap,
  });

  final String fileName;
  final Widget image;
  final VoidCallback onTap;

  @override
  State<_GalleryTile> createState() => _GalleryTileState();
}

class _GalleryTileState extends State<_GalleryTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Semantics(
      button: true,
      label: widget.fileName,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.onTap,
          onHover: (hovered) => setState(() => _hovered = hovered),
          borderRadius: BorderRadius.circular(AppRadius.tile),
          child: Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.tile),
              border: Border.all(
                color: _hovered ? chroma.accentBorder : chroma.borderSubtle,
                width: _hovered ? 2 : 1,
              ),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                widget.image,
                PositionedDirectional(
                  start: 8,
                  end: 8,
                  bottom: 8,
                  child: Text(
                    widget.fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.mono.copyWith(
                      fontSize: 10,
                      color: chroma.textTertiary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GalleryEmptyState extends StatelessWidget {
  const _GalleryEmptyState({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppSurface(
              level: AppSurfaceLevel.accent,
              padding: const EdgeInsets.all(AppSpacing.l),
              borderRadius: AppRadius.rL,
              child: Icon(
                AppIcons.imageNotSupported,
                size: 32,
                color: context.chroma.accentInk,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(color: context.chroma.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

class _ImagePageView extends StatefulWidget {
  final List<Attachment> images;
  final int initialIndex;

  const _ImagePageView({required this.images, required this.initialIndex});

  @override
  State<_ImagePageView> createState() => _ImagePageViewState();
}

class _ImagePageViewState extends State<_ImagePageView> {
  late PageController _pageController;
  late int _currentIndex;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _pageController = PageController(initialPage: _currentIndex);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        // Page view for images
        PageView.builder(
          controller: _pageController,
          onPageChanged: (index) {
            setState(() => _currentIndex = index);
          },
          itemCount: widget.images.length,
          itemBuilder: (context, index) {
            return _FullScreenImage(attachment: widget.images[index]);
          },
        ),
        // Page indicator
        if (widget.images.length > 1)
          Positioned(
            bottom: 32 + MediaQuery.of(context).viewPadding.bottom,
            left: 0,
            right: 0,
            child: Center(
              child: AppSurface(
                level: AppSurfaceLevel.overlay,
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.m,
                  vertical: AppSpacing.xs,
                ),
                borderRadius: AppRadius.rPill,
                child: Text(
                  '${_currentIndex + 1} / ${widget.images.length}',
                  style: TextStyle(
                    color: context.chroma.textPrimary,
                    fontSize: 14,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _FullScreenImage extends StatelessWidget {
  final Attachment attachment;

  const _FullScreenImage({required this.attachment});

  @override
  Widget build(BuildContext context) => FullScreenImageViewer._embedded(
    imagePath: attachment.filePath,
    title: attachment.fileName,
  );
}

/// Simple full-screen image viewer for a single image
class FullScreenImageViewer extends ConsumerStatefulWidget {
  final String imagePath;
  final String? title;

  const FullScreenImageViewer({super.key, required this.imagePath, this.title})
    : embedded = false;

  const FullScreenImageViewer._embedded({required this.imagePath, this.title})
    : embedded = true;

  /// Whether the gallery owns the surrounding page chrome.
  final bool embedded;

  static void show(BuildContext context, String imagePath, {String? title}) {
    Navigator.of(context).push(
      platformPageRoute(
        builder: (context) =>
            FullScreenImageViewer(imagePath: imagePath, title: title),
      ),
    );
  }

  @override
  ConsumerState<FullScreenImageViewer> createState() =>
      _FullScreenImageViewerState();
}

class _FullScreenImageViewerState extends ConsumerState<FullScreenImageViewer> {
  bool _isSaving = false;
  bool _isSharing = false;

  Future<void> _saveImage() async {
    if (_isSaving || _isSharing) return;
    final l10n = AppLocalizations.of(context)!;
    final saver = ref.read(chatFileSaveControllerProvider);
    setState(() => _isSaving = true);
    try {
      final saved = await bounded(
        () async {
          try {
            return await saver.saveImage(
              widget.imagePath,
              customName: p.basename(widget.imagePath),
            );
            // log-hygiene: ignore DownloadDestinationService reports cancellation.
          } on DownloadCancelled {
            return null;
          } finally {
            if (mounted) setState(() => _isSaving = false);
          }
        }(),
        within: InteractionBudgets.longOperation,
        onTimeout: LogEvents.chatAttachmentSaveFailed,
      );
      if (mounted && saved != null) {
        AppFeedback.success(context, l10n.imageSavedTo(saved));
      }
    } catch (error) {
      if (error is DownloadCancelled) return;
      if (!mounted) return;
      if (showDownloadLocationError(context, ref, error)) return;
      if (filePreviewSaveOutcomeUnknown(error)) {
        AppFeedback.warning(context, l10n.fileSaveUnconfirmed);
      } else {
        AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
      }
    }
  }

  Future<void> _shareImage() async {
    if (_isSaving || _isSharing) return;
    final l10n = AppLocalizations.of(context)!;
    final actions = ref.read(filePreviewActionsProvider);
    final box = context.findRenderObject() as RenderBox;
    final origin = box.localToGlobal(Offset.zero) & box.size;
    setState(() => _isSharing = true);
    try {
      await bounded(
        () async {
          try {
            final bytes = await actions.readLocal(widget.imagePath);
            await actions.share(
              bytes: bytes,
              name: p.basename(widget.imagePath),
              mimeType: lookupMimeType(widget.imagePath, headerBytes: bytes),
              origin: origin,
            );
          } finally {
            if (mounted) setState(() => _isSharing = false);
          }
        }(),
        within: InteractionBudgets.longOperation,
        onTimeout: LogEvents.chatAttachmentShareFailed,
      );
    } catch (error) {
      if (!mounted) return;
      if (error is TimeoutException) {
        AppFeedback.warning(context, l10n.hermesProblemTimedOut);
      } else {
        AppFeedback.error(context, l10n.failedToShare(l10n.unknownError));
      }
    }
  }

  List<Widget> _actions(AppLocalizations l10n) => [
    IconButton(
      icon: const Icon(AppIcons.saveAlt),
      onPressed: _isSaving || _isSharing ? null : _saveImage,
      tooltip: l10n.saveToDevice,
    ),
    IconButton(
      icon: const Icon(AppIcons.share),
      onPressed: _isSaving || _isSharing ? null : _shareImage,
      tooltip: l10n.share,
    ),
  ];

  Widget _buildImage(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return ColoredBox(
      color: Colors.black,
      child: InteractiveViewer(
        minScale: 0.5,
        maxScale: 4.0,
        child: Center(
          child: Image.file(
            File(widget.imagePath),
            semanticLabel: widget.title ?? p.basename(widget.imagePath),
            fit: BoxFit.contain,
            errorBuilder: (_, error, _) {
              AppLogger.instance.event(
                LogEvents.chatImageRenderDegraded,
                fields: {
                  'entityKind': LogValue.token('image_gallery_viewer'),
                  'errorRuntimeType': LogValue.errorType(error),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.imageRenderFailed,
                  ),
                },
                error: error,
              );
              return Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    AppIcons.brokenImage,
                    size: 64,
                    color: Colors.white.withValues(alpha: 0.5),
                  ),
                  const SizedBox(height: AppSpacing.l),
                  Text(
                    l10n.failedToLoadImage,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.7),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    if (widget.embedded) {
      return Stack(
        children: [
          Positioned.fill(child: _buildImage(context)),
          PositionedDirectional(
            top: AppSpacing.s,
            start: AppSpacing.s,
            child: Material(
              color: context.chroma.chrome,
              borderRadius: AppRadius.rM,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: _actions(l10n),
              ),
            ),
          ),
        ],
      );
    }
    return AppCanvas(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: context.chroma.chrome,
          foregroundColor: context.chroma.textPrimary,
          surfaceTintColor: Colors.transparent,
          title: widget.title != null ? Text(widget.title!) : null,
          actions: _actions(l10n),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(1),
            child: Container(height: 1, color: context.chroma.borderSubtle),
          ),
        ),
        body: _buildImage(context),
      ),
    );
  }
}
