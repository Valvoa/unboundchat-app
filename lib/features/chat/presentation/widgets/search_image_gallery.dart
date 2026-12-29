// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/database/database.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../providers/chat_providers.dart';
import '../../data/providers/chat_image_loader.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';

/// Widget to display search images in a gallery format
class SearchImageGallery extends ConsumerWidget {
  final int messageId;

  const SearchImageGallery({super.key, required this.messageId});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final imagesAsync = ref.watch(messageSearchImagesProvider(messageId));

    return imagesAsync.view(
      data: (images) {
        if (images.isEmpty) return const SizedBox.shrink();
        return _ImageGalleryContent(images: images);
      },
      loading: () => const SizedBox.shrink(),
      event: LogEvents.uiSectionUnavailable,
      style: AsyncErrorStyle.inline,
      fields: {'section': LogValue.token('chat_search_images')},
    );
  }
}

class _ImageGalleryContent extends StatelessWidget {
  final List<SearchImage> images;

  const _ImageGalleryContent({required this.images});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;

    return Container(
      margin: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Header
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Row(
              children: [
                Icon(
                  AppIcons.imageSearch,
                  size: 14,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 6),
                Text(
                  l10n.imagesFromSearch,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          // Image grid
          SizedBox(
            height: _calculateGridHeight(images.length),
            child: _buildImageGrid(context, images),
          ),
        ],
      ),
    );
  }

  double _calculateGridHeight(int count) {
    if (count == 1) return 180;
    if (count == 2) return 120;
    if (count <= 4) return 200;
    return 260; // For 5+ images
  }

  Widget _buildImageGrid(BuildContext context, List<SearchImage> images) {
    if (images.length == 1) {
      return _SingleImage(image: images[0]);
    }

    if (images.length == 2) {
      return Row(
        children: [
          Expanded(child: _GridImage(images: images, index: 0)),
          const SizedBox(width: 4),
          Expanded(child: _GridImage(images: images, index: 1)),
        ],
      );
    }

    if (images.length == 3) {
      return Row(
        children: [
          Expanded(flex: 2, child: _GridImage(images: images, index: 0)),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              children: [
                Expanded(child: _GridImage(images: images, index: 1)),
                const SizedBox(height: 4),
                Expanded(child: _GridImage(images: images, index: 2)),
              ],
            ),
          ),
        ],
      );
    }

    if (images.length == 4) {
      return Column(
        children: [
          Expanded(
            child: Row(
              children: [
                Expanded(child: _GridImage(images: images, index: 0)),
                const SizedBox(width: 4),
                Expanded(child: _GridImage(images: images, index: 1)),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Expanded(
            child: Row(
              children: [
                Expanded(child: _GridImage(images: images, index: 2)),
                const SizedBox(width: 4),
                Expanded(child: _GridImage(images: images, index: 3)),
              ],
            ),
          ),
        ],
      );
    }

    // 5+ images: Show first 4 with a "+X more" overlay on the last
    final remainingCount = images.length - 4;

    return Column(
      children: [
        Expanded(
          child: Row(
            children: [
              Expanded(child: _GridImage(images: images, index: 0)),
              const SizedBox(width: 4),
              Expanded(child: _GridImage(images: images, index: 1)),
            ],
          ),
        ),
        const SizedBox(height: 4),
        Expanded(
          child: Row(
            children: [
              Expanded(child: _GridImage(images: images, index: 2)),
              const SizedBox(width: 4),
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _GridImage(images: images, index: 3),
                    if (remainingCount > 0)
                      IgnorePointer(
                        child: Container(
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Center(
                            child: Text(
                              '+$remainingCount',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 20,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SingleImage extends StatelessWidget {
  final SearchImage image;

  const _SingleImage({required this.image});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => _showImageViewer(context, [image], 0),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: _GuardedSearchImage(
          imageUrl: image.thumbnailUrl ?? image.url,
          fit: BoxFit.cover,
          width: double.infinity,
        ),
      ),
    );
  }
}

class _GridImage extends StatelessWidget {
  final List<SearchImage> images;
  final int index;

  const _GridImage({required this.images, required this.index});

  SearchImage get image => images[index];

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => _showImageViewer(context, images, index),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: _GuardedSearchImage(
          imageUrl: image.thumbnailUrl ?? image.url,
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
        ),
      ),
    );
  }
}

class _ImagePlaceholder extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
    );
  }
}

class _ImageError extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Icon(
        AppIcons.brokenImageOutlined,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }
}

void _showImageViewer(
  BuildContext context,
  List<SearchImage> images,
  int initialIndex,
) {
  showAppDialog(
    context: context,
    builder: (_) => _SearchImageViewer(
      images: images,
      initialIndex: initialIndex,
      actionContext: context,
    ),
  );
}

class _SearchImageViewer extends StatefulWidget {
  const _SearchImageViewer({
    required this.images,
    required this.initialIndex,
    required this.actionContext,
  });

  final BuildContext actionContext;
  final List<SearchImage> images;
  final int initialIndex;

  @override
  State<_SearchImageViewer> createState() => _SearchImageViewerState();
}

class _SearchImageViewerState extends State<_SearchImageViewer> {
  late final _controller = PageController(initialPage: widget.initialIndex);
  late int _index = widget.initialIndex;
  final _elapsed = Stopwatch()..start();

  @override
  void initState() {
    super.initState();
    _reportNavigation('started');
  }

  void _reportNavigation(String phase) {
    AppLogger.instance.event(
      LogEvents.uiNavigationStackObserved,
      fields: {
        'section': LogValue.token('chat_search_images'),
        'phase': LogValue.token(phase),
        'index': LogValue.count(_index),
        'count': LogValue.count(widget.images.length),
        'elapsedMs': LogValue.elapsed(_elapsed.elapsed),
      },
    );
  }

  @override
  void dispose() {
    _reportNavigation('ok');
    _controller.dispose();
    super.dispose();
  }

  Widget _buildImage(SearchImage image) => InteractiveViewer(
    key: ValueKey(image.id),
    child: _GuardedSearchImage(imageUrl: image.url, fit: BoxFit.contain),
  );

  @override
  Widget build(BuildContext context) {
    final dialogContext = context;
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final image = widget.images[_index];

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Image
          Flexible(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: widget.images.length == 1
                  ? _buildImage(image)
                  : Focus(
                      autofocus: true,
                      onKeyEvent: (_, event) {
                        if (event is! KeyDownEvent) {
                          return KeyEventResult.ignored;
                        }
                        final direction =
                            event.logicalKey == LogicalKeyboardKey.arrowRight
                            ? 1
                            : event.logicalKey == LogicalKeyboardKey.arrowLeft
                            ? -1
                            : 0;
                        if (direction == 0) return KeyEventResult.ignored;
                        final next = _index + direction;
                        if (next >= 0 && next < widget.images.length) {
                          _controller.jumpToPage(next);
                        }
                        return KeyEventResult.handled;
                      },
                      child: PageView.builder(
                        controller: _controller,
                        itemCount: widget.images.length,
                        onPageChanged: (index) {
                          setState(() => _index = index);
                          _reportNavigation('page');
                        },
                        itemBuilder: (_, index) =>
                            _buildImage(widget.images[index]),
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 12),
          // Info card
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colorScheme.surface,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (image.title != null) ...[
                  SelectableText(
                    image.title!,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: colorScheme.onSurface,
                    ),
                    maxLines: 2,
                  ),
                  const SizedBox(height: 4),
                ],
                if (image.sourceName != null)
                  SelectableText(
                    image.sourceName!,
                    style: TextStyle(
                      fontSize: 12,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => Navigator.pop(dialogContext),
                        icon: const Icon(AppIcons.close, size: 18),
                        label: Text(l10n.close),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () async {
                          final navigator = Navigator.of(dialogContext);
                          navigator.pop();
                          await runGuardedAction<bool>(
                            widget.actionContext,
                            event: LogEvents.chatSearchImageSourceOpenFailed,
                            within: InteractionBudgets.provider,
                            failureMessage: (l10n) =>
                                l10n.couldNotOpenUrl(l10n.unknownError),
                            action: () async {
                              final sourceUrl = image.sourceUrl;
                              if (sourceUrl == null) {
                                throw StateError('source_url_unavailable');
                              }
                              final uri = Uri.parse(sourceUrl);
                              if ((uri.scheme != 'http' &&
                                      uri.scheme != 'https') ||
                                  uri.host.isEmpty ||
                                  Uri.decodeComponent(
                                    uri.host,
                                  ).contains(RegExp(r'[\s\\/?#@]'))) {
                                throw StateError('source_url_unavailable');
                              }
                              if (!await canLaunchUrl(uri)) {
                                throw StateError('source_url_unavailable');
                              }
                              final launched = await launchUrl(
                                uri,
                                mode: LaunchMode.externalApplication,
                              );
                              if (!launched) {
                                throw StateError('source_url_open_failed');
                              }
                              return true;
                            },
                          );
                        },
                        icon: const Icon(AppIcons.openInNew, size: 18),
                        label: Text(l10n.sourceLabel),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Search results retain their existing load behavior through the same checked
/// byte loader as chat images. Each mounted thumbnail owns its cancellation.
class _GuardedSearchImage extends ConsumerStatefulWidget {
  const _GuardedSearchImage({
    required this.imageUrl,
    required this.fit,
    this.width,
    this.height,
  });

  final String imageUrl;
  final BoxFit fit;
  final double? width;
  final double? height;

  @override
  ConsumerState<_GuardedSearchImage> createState() =>
      _GuardedSearchImageState();
}

class _GuardedSearchImageState extends ConsumerState<_GuardedSearchImage> {
  late Future<ChatImageData> _image;
  late ChatImageLoadCancellation _cancellation;

  @override
  void initState() {
    super.initState();
    _startLoad();
  }

  void _startLoad() {
    _cancellation = ChatImageLoadCancellation();
    _image = ref
        .read(chatImageLoaderProvider)
        .load(widget.imageUrl, cancellation: _cancellation);
  }

  @override
  void didUpdateWidget(_GuardedSearchImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != widget.imageUrl) {
      _cancellation.cancel();
      _startLoad();
    }
  }

  @override
  void dispose() {
    _cancellation.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<ChatImageData>(
    future: _image,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return SizedBox(
          width: widget.width ?? 200,
          height: widget.height ?? 200,
          child: _ImagePlaceholder(),
        );
      }
      if (snapshot.hasError || snapshot.data == null) {
        AppLogger.instance.event(
          LogEvents.chatImageRenderDegraded,
          fields: {
            'entityKind': LogValue.token('search_image_load'),
            'errorRuntimeType': LogValue.errorType(snapshot.error),
            'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
          },
          error: snapshot.error,
        );
        return SizedBox(
          width: widget.width ?? 200,
          height: widget.height ?? 200,
          child: _ImageError(),
        );
      }
      return Image.memory(
        snapshot.data!.bytes,
        fit: widget.fit,
        width: widget.width,
        height: widget.height,
        errorBuilder: (_, error, _) {
          AppLogger.instance.event(
            LogEvents.chatImageRenderDegraded,
            fields: {
              'entityKind': LogValue.token('search_image_decode'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
            },
            error: error,
          );
          return _ImageError();
        },
      );
    },
  );
}
