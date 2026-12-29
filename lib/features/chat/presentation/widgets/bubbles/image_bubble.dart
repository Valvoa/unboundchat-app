// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../settings/presentation/widgets/download_location_controls.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../core/local_data/local_data_identity.dart';
import '../../../../../core/utils/app_directories.dart';
import 'package:share_plus/share_plus.dart';
import 'package:super_clipboard/super_clipboard.dart';

import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/config/page_transitions.dart';
import '../../../../../core/config/platform_ui.dart';
import '../../../../../core/database/database.dart';
import '../../../../../core/errors/exceptions.dart';
import '../../../../../core/utils/haptic_helper.dart';
import '../../../../../l10n/app_localizations.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../data/providers/chat_image_loader.dart';
import '../../../data/providers/chat_utility_providers.dart';
import '../assistant_remote_image.dart';
import '../message_bubble.dart' show MessageBubble;
import 'pixel_dissolve.dart';
import 'text_bubble.dart';

/// Renders an assistant-generated image inside the chat bubble.
///
/// Pulls companion markdown (with image payloads removed) above
/// the image, requests per-image consent before loading remote URLs, and
/// wires up tap-to-expand plus right-click save/copy/delete on desktop.
class GeneratedImageBubble extends ConsumerStatefulWidget {
  final Message message;
  final String imageUrl;
  final VoidCallback? onDelete;
  final bool freshArrival;

  const GeneratedImageBubble({
    super.key,
    required this.message,
    required this.imageUrl,
    this.freshArrival = false,
    this.onDelete,
  });

  @override
  ConsumerState<GeneratedImageBubble> createState() =>
      _GeneratedImageBubbleState();
}

class _GeneratedImageBubbleState extends ConsumerState<GeneratedImageBubble> {
  bool _remoteLoadRequested = false;
  Uint8List? _decodedImageBytes;
  bool _base64DecodeFailed = false;
  late bool _animateThisLoad;
  Object? _lastLoggedImageDecodeError;
  ChatImageLoadCancellation? _inlineLoadCancellation;
  final _actionLoadCancellations = <ChatImageLoadCancellation>{};

  Message get message => widget.message;
  String get imageUrl => widget.imageUrl;
  VoidCallback? get onDelete => widget.onDelete;

  @override
  void initState() {
    super.initState();
    _animateThisLoad = widget.freshArrival;
    _loadBase64Image();
  }

  @override
  void didUpdateWidget(GeneratedImageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != imageUrl) {
      _inlineLoadCancellation?.cancel();
      _cancelActionLoads();
      _remoteLoadRequested = false;
      _animateThisLoad = widget.freshArrival;
      _lastLoggedImageDecodeError = null;
      _loadBase64Image();
    }
  }

  @override
  void dispose() {
    _inlineLoadCancellation?.cancel();
    _cancelActionLoads();
    super.dispose();
  }

  void _cancelActionLoads() {
    for (final cancellation in _actionLoadCancellations) {
      cancellation.cancel();
    }
    _actionLoadCancellations.clear();
  }

  void _loadBase64Image() {
    _decodedImageBytes = null;
    _base64DecodeFailed = false;
    if (!imageUrl.startsWith('data:image/')) return;

    final cancellation = ChatImageLoadCancellation();
    _inlineLoadCancellation = cancellation;
    unawaited(_finishBase64ImageLoad(cancellation));
  }

  Future<void> _finishBase64ImageLoad(
    ChatImageLoadCancellation cancellation,
  ) async {
    try {
      final image = await ref
          .read(chatImageLoaderProvider)
          .load(imageUrl, cancellation: cancellation);
      if (!mounted || cancellation.isCancelled) return;
      setState(() {
        _decodedImageBytes = image.bytes;
      });
    } catch (error, stackTrace) {
      if (!mounted || cancellation.isCancelled) return;
      setState(() => _base64DecodeFailed = true);
      AppLogger.instance.event(
        LogEvents.chatGeneratedImageDecodeFailed,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<ChatImageData> _resolveImage(Uint8List? cachedBytes) async {
    final cancellation = ChatImageLoadCancellation();
    _actionLoadCancellations.add(cancellation);
    try {
      final image = await ref
          .read(chatImageLoaderProvider)
          .load(imageUrl, cachedBytes: cachedBytes, cancellation: cancellation);
      return image;
    } finally {
      _actionLoadCancellations.remove(cancellation);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final imageWidth = math.max(
      1.0,
      math.min(280.0, MediaQuery.sizeOf(context).width - 64),
    );
    final imageHeight = math.min(320.0, imageWidth * 8 / 7);
    // Extract any text content, filtering out base64 data and image URLs
    final textContent = MessageBubble.getCleanTextContent(message.content);

    // Check if this is a base64 data URL
    final isBase64 = imageUrl.startsWith('data:image/');

    Widget imageWidget;
    Uint8List? imageBytes;

    if (isBase64) {
      imageBytes = _decodedImageBytes;
      if (_base64DecodeFailed) {
        imageWidget = _buildImageError(
          colorScheme,
          AppLocalizations.of(context)!.failedToLoadImage,
        );
      } else if (imageBytes == null) {
        imageWidget = StripedImagePlaceholder(
          child: Text(
            AppLocalizations.of(context)!.generatedImage,
            style: AppTypography.mono.copyWith(
              fontSize: 11,
              color: context.chroma.textTertiary,
            ),
          ),
        );
      } else {
        imageWidget = Image.memory(
          imageBytes,
          fit: BoxFit.cover,
          // Limit decoded size for memory efficiency
          cacheWidth: 800,
          errorBuilder: (context, error, stackTrace) {
            if (!identical(_lastLoggedImageDecodeError, error)) {
              _lastLoggedImageDecodeError = error;
              AppLogger.instance.event(
                LogEvents.chatGeneratedImageDecodeFailed,
                fields: {
                  'errorRuntimeType': LogValue.errorType(error),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.imageRenderFailed,
                  ),
                },
                error: error,
                stackTrace: stackTrace ?? StackTrace.current,
              );
            }
            return _buildImageError(
              colorScheme,
              AppLocalizations.of(context)!.failedToLoadImage,
            );
          },
        );
      }
    } else {
      imageBytes = _decodedImageBytes;
      imageWidget = AssistantRemoteImage(
        imageUrl: imageUrl,
        placeholderWidth: 256,
        placeholderHeight: 256,
        fit: BoxFit.contain,
        onLoadRequested: () => setState(() => _remoteLoadRequested = true),
        onLoaded: (bytes) {
          if (mounted) setState(() => _decodedImageBytes = bytes);
        },
      );
    }

    final canInteractWithImage = isBase64 || _remoteLoadRequested;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (textContent.isNotEmpty) ...[
          TextBubble(
            message: message,
            contentOverride: textContent,
            isUser: false,
            richContentPolicy: MessageTextRichContentPolicy.textOnly,
          ),
          const SizedBox(height: 8),
        ],
        GestureDetector(
          onTap: canInteractWithImage
              ? () => _showGeneratedImageViewer(context, imageBytes)
              : null,
          onSecondaryTapUp: PlatformUI.isDesktop && canInteractWithImage
              ? (details) async {
                  await _showImageContextMenu(
                    context,
                    ref,
                    details.globalPosition,
                    imageBytes,
                  );
                }
              : null,
          child: Stack(
            children: [
              Container(
                width: imageWidth,
                height: imageHeight,
                clipBehavior: Clip.hardEdge,
                decoration: BoxDecoration(
                  borderRadius: AppRadius.rM,
                  border: Border.all(color: context.chroma.borderSubtle),
                ),
                // Keep the consent loader mounted when its decoded bytes arrive.
                child: PixelDissolve(
                  enabled: _animateThisLoad && imageBytes != null,
                  child: imageWidget,
                ),
              ),
              if (canInteractWithImage)
                PositionedDirectional(
                  end: 8,
                  bottom: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: context.chroma.surfaceRaised.withValues(alpha: .9),
                      borderRadius: AppRadius.rS,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          AppIcons.openInFull,
                          size: 14,
                          color: context.chroma.textPrimary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          AppLocalizations.of(context)!.tapToView,
                          style: AppTypography.chatBody.copyWith(
                            color: context.chroma.textPrimary,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildImageError(ColorScheme colorScheme, String errorMessage) {
    return Container(
      width: 256,
      height: 256,
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(AppIcons.brokenImage, size: 48, color: colorScheme.error),
          const SizedBox(height: 8),
          Text(errorMessage, style: TextStyle(color: colorScheme.error)),
        ],
      ),
    );
  }

  void _showGeneratedImageViewer(BuildContext context, Uint8List? imageBytes) {
    Navigator.of(context).push(
      platformPageRoute(
        builder: (context) =>
            _GeneratedImageViewer(imageUrl: imageUrl, imageBytes: imageBytes),
      ),
    );
  }

  /// Show image-specific context menu on right-click (desktop only)
  Future<void> _showImageContextMenu(
    BuildContext context,
    WidgetRef ref,
    Offset position,
    Uint8List? imageBytes,
  ) async {
    if (!PlatformUI.isDesktop) return;

    final l10n = AppLocalizations.of(context)!;
    final colorScheme = Theme.of(context).colorScheme;

    final value = await showAppMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx + 1,
        position.dy + 1,
      ),
      items: [
        PopupMenuItem(
          value: 'saveImage',
          child: Row(
            children: [
              Icon(AppIcons.saveAlt, size: 20, color: colorScheme.onSurface),
              const SizedBox(width: 12),
              Text(l10n.saveToDevice),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'copyImage',
          child: Row(
            children: [
              Icon(AppIcons.image, size: 20, color: colorScheme.onSurface),
              const SizedBox(width: 12),
              Text(l10n.copyImage),
            ],
          ),
        ),
        if (onDelete != null) ...[
          const PopupMenuDivider(),
          PopupMenuItem(
            value: 'delete',
            child: Row(
              children: [
                Icon(AppIcons.delete, size: 20, color: colorScheme.error),
                const SizedBox(width: 12),
                Text(l10n.delete, style: TextStyle(color: colorScheme.error)),
              ],
            ),
          ),
        ],
      ],
    );
    if (value == null || !context.mounted) return;
    HapticHelper.selection();
    switch (value) {
      case 'saveImage':
        final outcome =
            await runGuardedAction<
              ({
                Object? error,
                StackTrace? stackTrace,
                String? successMessage,
                bool unconfirmed,
              })
            >(
              context,
              event: LogEvents.chatGeneratedImageSaveFailed,
              action: () async {
                try {
                  final image = await _resolveImage(imageBytes);
                  final bytes = image.bytes;
                  final extension = _exportFormat(image.mimeType).extension;
                  final timestamp = DateTime.now().millisecondsSinceEpoch;
                  final fileName = 'generated_image_$timestamp.$extension';

                  final fileSaver = ref.read(chatFileSaveControllerProvider);
                  final savedPath = await fileSaver.saveImageBytes(
                    bytes,
                    fileName: fileName,
                  );
                  return (
                    error: null,
                    stackTrace: null,
                    successMessage: PlatformUI.isDesktop
                        ? l10n.fileSaved
                        : l10n.imageSavedTo(savedPath),
                    unconfirmed: false,
                  );
                } catch (error, stackTrace) {
                  if (error is DownloadCancelled) {
                    return (
                      error: null,
                      stackTrace: null,
                      successMessage: null,
                      unconfirmed: false,
                    );
                  }
                  if (error is LoggableError &&
                      error.errorCode ==
                          AppErrorCode.downloadLocationUnavailable) {
                    return (
                      error: error,
                      stackTrace: stackTrace,
                      successMessage: null,
                      unconfirmed: false,
                    );
                  }
                  if (!_isFileSaveOutcomeUnknown(error)) rethrow;
                  return (
                    error: error,
                    stackTrace: stackTrace,
                    successMessage: null,
                    unconfirmed: true,
                  );
                }
              },
              failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
            );
        if (!context.mounted || outcome == null) return;
        if (outcome.error != null &&
            showDownloadLocationError(context, ref, outcome.error!)) {
          return;
        }
        if (outcome.unconfirmed) {
          AppLogger.instance.event(
            LogEvents.chatGeneratedImageSaveFailed,
            error: outcome.error,
            stackTrace: outcome.stackTrace,
          );
          AppFeedback.warning(
            context,
            l10n.fileSaveUnconfirmed,
            placement: ToastPlacement.aboveComposer,
          );
        } else if (outcome.successMessage != null) {
          AppFeedback.success(
            context,
            outcome.successMessage!,
            placement: ToastPlacement.aboveComposer,
          );
        }
        break;
      case 'copyImage':
        final copied = await runGuardedAction<bool>(
          context,
          event: LogEvents.chatGeneratedImageCopyFailed,
          action: () async {
            final image = await _resolveImage(imageBytes);
            final clipboard = SystemClipboard.instance;
            if (clipboard == null) return false;
            final item = DataWriterItem();
            item.add(_exportFormat(image.mimeType).clipboard(image.bytes));
            await clipboard.write([item]);
            return true;
          },
          failureMessage: (l10n) => l10n.failedToCopyImage,
        );
        if (copied == true && context.mounted) {
          AppFeedback.success(
            context,
            l10n.copiedToClipboard,
            placement: ToastPlacement.aboveComposer,
          );
        }
        break;
      case 'delete':
        onDelete?.call();
        break;
    }
  }
}

/// Fullscreen viewer for generated images (supports both base64 and network URLs).
class _GeneratedImageViewer extends ConsumerStatefulWidget {
  final String imageUrl;
  final Uint8List? imageBytes;

  const _GeneratedImageViewer({required this.imageUrl, this.imageBytes});

  @override
  ConsumerState<_GeneratedImageViewer> createState() =>
      _GeneratedImageViewerState();
}

class _GeneratedImageViewerState extends ConsumerState<_GeneratedImageViewer> {
  bool _isSaving = false;
  bool _isSharing = false;
  ChatImageLoadCancellation? _loadCancellation;
  late Future<ChatImageData> _imageFuture;

  @override
  void initState() {
    super.initState();
    _startImageLoad();
  }

  @override
  void didUpdateWidget(_GeneratedImageViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != widget.imageUrl ||
        !identical(oldWidget.imageBytes, widget.imageBytes)) {
      _loadCancellation?.cancel();
      _startImageLoad();
    }
  }

  @override
  void dispose() {
    _loadCancellation?.cancel();
    super.dispose();
  }

  void _startImageLoad() {
    final cancellation = ChatImageLoadCancellation();
    _loadCancellation = cancellation;
    _imageFuture = ref
        .read(chatImageLoaderProvider)
        .load(
          widget.imageUrl,
          cachedBytes: widget.imageBytes,
          cancellation: cancellation,
        );
  }

  Future<File> _getImageFile() async {
    // Resolve the bytes before touching the filesystem: a malformed data URL or
    // a failed download then surfaces as itself, rather than leaving a
    // zero-byte temp file behind and failing on the write.
    final image = await _imageFuture;
    final bytes = image.bytes;
    final extension = _exportFormat(image.mimeType).extension;

    final tempDir = await AppDirectories.getCacheDirectory(
      identity: ref.read(localDataIdentityProvider),
    );
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final file = File('${tempDir.path}/generated_image_$timestamp.$extension');
    await file.writeAsBytes(bytes);
    return file;
  }

  Future<void> _saveImage() async {
    if (_isSaving) return;
    setState(() => _isSaving = true);
    final l10n = AppLocalizations.of(context)!;

    try {
      final fileSaver = ref.read(chatFileSaveControllerProvider);
      final image = await _imageFuture;
      final bytes = image.bytes;
      final extension = _exportFormat(image.mimeType).extension;
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final fileName = 'generated_image_$timestamp.$extension';
      final savedPath = await fileSaver.saveImageBytes(
        bytes,
        fileName: fileName,
      );
      if (mounted) {
        AppFeedback.show(
          context,
          message: PlatformUI.isDesktop
              ? l10n.fileSaved
              : l10n.imageSavedTo(savedPath),
          level: FeedbackLevel.success,
          placement: ToastPlacement.aboveComposer,
          actionLabel: 'OK',
          onAction: () {},
        );
      }
    } catch (error, stackTrace) {
      if (error is DownloadCancelled) return;
      AppLogger.instance.event(
        LogEvents.chatImageViewerSaveFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        if (showDownloadLocationError(context, ref, error)) return;
        if (_isFileSaveOutcomeUnknown(error)) {
          AppFeedback.warning(
            context,
            l10n.fileSaveUnconfirmed,
            placement: ToastPlacement.aboveComposer,
          );
        } else {
          AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
        }
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _shareImage(Rect origin) async {
    if (_isSharing) return;
    setState(() => _isSharing = true);
    final l10n = AppLocalizations.of(context)!;

    try {
      final file = await _getImageFile();
      try {
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(file.path)],
            text: l10n.generatedImage,
            sharePositionOrigin: origin,
          ),
        );
      } finally {
        // The native handoff must settle before its source copy is retired,
        // including when the viewer was disposed while the sheet was open.
        try {
          await file.delete();
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.chatImageViewerShareFailed,
            fields: {
              'entityKind': LogValue.token('generated_image_share_cleanup'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                AppErrorCode.operationFileSystemFailed,
              ),
            },
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatImageViewerShareFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.error(context, l10n.failedToShare(l10n.unknownError));
      }
    } finally {
      if (mounted) setState(() => _isSharing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final imageWidget = FutureBuilder<ChatImageData>(
      future: _imageFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(
            child: CircularProgressIndicator(color: Colors.white),
          );
        }
        final image = snapshot.data;
        if (snapshot.hasError || image == null) {
          AppLogger.instance.event(
            LogEvents.chatImageRenderDegraded,
            fields: {
              'entityKind': LogValue.token('generated_image_viewer_load'),
              'errorRuntimeType': LogValue.errorType(snapshot.error),
              'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
            },
            error: snapshot.error,
          );
          return Center(
            child: Text(
              l10n.failedToLoadImage,
              style: const TextStyle(color: Colors.white),
            ),
          );
        }
        return Image.memory(
          image.bytes,
          fit: BoxFit.contain,
          cacheWidth: 1200,
          errorBuilder: (_, error, _) {
            AppLogger.instance.event(
              LogEvents.chatImageRenderDegraded,
              fields: {
                'entityKind': LogValue.token('generated_image_viewer_decode'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
              },
              error: error,
            );
            return Center(
              child: Text(
                l10n.failedToLoadImage,
                style: const TextStyle(color: Colors.white),
              ),
            );
          },
        );
      },
    );

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(l10n.generatedImage),
        actions: [
          Builder(
            builder: (shareContext) => IconButton(
              icon: _isSharing
                  ? const SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(AppIcons.share),
              onPressed: _isSharing
                  ? null
                  : () {
                      final box = shareContext.findRenderObject()! as RenderBox;
                      final origin = box.localToGlobal(Offset.zero) & box.size;
                      _shareImage(origin);
                    },
              tooltip: l10n.share,
            ),
          ),
          IconButton(
            icon: _isSaving
                ? const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(AppIcons.saveAlt),
            onPressed: _isSaving ? null : _saveImage,
            tooltip: l10n.saveToDevice,
          ),
        ],
      ),
      body: InteractiveViewer(
        minScale: 0.5,
        maxScale: 4.0,
        child: Center(child: imageWidget),
      ),
    );
  }
}

bool _isFileSaveOutcomeUnknown(Object error) {
  if (error is! LoggableError) return false;
  return switch (error.errorCode) {
    AppErrorCode.fileSaveDestinationOutcomeUnknown ||
    AppErrorCode.fileSaveStagingOutcomeUnknown ||
    AppErrorCode.fileSaveGalleryOutcomeUnknown => true,
    _ => false,
  };
}

// The guarded loader detects these formats from the bytes, including cached
// bytes. Keep that result through every OS handoff rather than relabeling it.
({String extension, SimpleFileFormat clipboard}) _exportFormat(String mime) =>
    switch (mime) {
      'image/jpeg' => (extension: 'jpg', clipboard: Formats.jpeg),
      'image/webp' => (extension: 'webp', clipboard: Formats.webp),
      'image/gif' => (extension: 'gif', clipboard: Formats.gif),
      'image/png' => (extension: 'png', clipboard: Formats.png),
      _ => throw UnsupportedError('Unsupported generated image format'),
    };
