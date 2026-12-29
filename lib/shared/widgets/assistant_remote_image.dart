// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

import '../../core/errors/exceptions.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../l10n/app_localizations.dart';
import '../data/providers/chat_image_loader.dart';

/// Defers loading an assistant-provided remote image until the user taps it.
class AssistantRemoteImage extends ConsumerStatefulWidget {
  final String imageUrl;
  final double placeholderWidth;
  final double placeholderHeight;
  final BoxFit fit;
  final VoidCallback? onLoadRequested;
  final ValueChanged<Uint8List>? onLoaded;

  const AssistantRemoteImage({
    super.key,
    required this.imageUrl,
    required this.placeholderWidth,
    required this.placeholderHeight,
    this.fit = BoxFit.contain,
    this.onLoadRequested,
    this.onLoaded,
  });

  @override
  ConsumerState<AssistantRemoteImage> createState() =>
      _AssistantRemoteImageState();
}

class _AssistantRemoteImageState extends ConsumerState<AssistantRemoteImage> {
  bool _loadRequested = false;
  bool _isLoading = false;
  Uint8List? _imageBytes;
  Object? _loadError;
  ChatImageLoadCancellation? _cancellation;

  @override
  void initState() {
    super.initState();
    if (widget.imageUrl.startsWith('data:')) _loadImage();
  }

  @override
  void didUpdateWidget(AssistantRemoteImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != widget.imageUrl) {
      _cancellation?.cancel();
      _loadRequested = false;
      _isLoading = false;
      _imageBytes = null;
      _loadError = null;
      if (widget.imageUrl.startsWith('data:')) _loadImage();
    }
  }

  @override
  void dispose() {
    _cancellation?.cancel();
    super.dispose();
  }

  Future<void> _loadImage() async {
    _cancellation?.cancel();
    final cancellation = ChatImageLoadCancellation();
    _cancellation = cancellation;
    setState(() {
      _loadRequested = true;
      _isLoading = true;
      _imageBytes = null;
      _loadError = null;
    });
    widget.onLoadRequested?.call();

    try {
      final image = await ref
          .read(chatImageLoaderProvider)
          .load(widget.imageUrl, cancellation: cancellation);
      if (!mounted || cancellation.isCancelled) return;
      setState(() {
        _imageBytes = image.bytes;
        _isLoading = false;
      });
      widget.onLoaded?.call(image.bytes);
    } catch (error) {
      if (!mounted || cancellation.isCancelled) return;
      AppLogger.instance.event(
        LogEvents.chatImageRenderDegraded,
        fields: {
          'entityKind': LogValue.token('consent_image_load'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
        },
      );
      setState(() {
        _loadError = error;
        _isLoading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_loadRequested) {
      return _buildPlaceholder(context);
    }

    if (_isLoading) {
      return SizedBox(
        width: widget.placeholderWidth,
        height: widget.placeholderHeight,
        child: Center(
          child: CircularProgressIndicator(color: context.chroma.accent),
        ),
      );
    }
    if (_loadError != null || _imageBytes == null) {
      return _buildPlaceholder(context, failed: true);
    }
    return Image.memory(
      _imageBytes!,
      fit: widget.fit,
      errorBuilder: (_, error, _) {
        AppLogger.instance.event(
          LogEvents.chatImageRenderDegraded,
          fields: {
            'entityKind': LogValue.token('assistant_remote_image'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
          },
          error: error,
        );
        return SizedBox(
          width: widget.placeholderWidth,
          height: widget.placeholderHeight,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                AppIcons.brokenImage,
                color: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(height: AppSpacing.s),
              Text(
                AppLocalizations.of(context)!.failedToLoadImage,
                style: AppTypography.supporting.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPlaceholder(BuildContext context, {bool failed = false}) {
    final l10n = AppLocalizations.of(context)!;
    final uri = Uri.tryParse(widget.imageUrl);
    final host = uri?.host.isNotEmpty == true ? uri!.host : widget.imageUrl;

    return Semantics(
      button: true,
      onTap: _loadImage,
      label:
          '${failed ? l10n.retry : l10n.tapToLoadImage}: ${l10n.remoteImageFrom(host)}',
      excludeSemantics: true,
      child: Material(
        color: context.chroma.surfaceRaised,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.rM,
          side: BorderSide(color: context.chroma.borderSubtle),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('assistant-remote-image-load:${widget.imageUrl}'),
          onTap: _loadImage,
          child: SizedBox(
            width: widget.placeholderWidth,
            height: widget.placeholderHeight,
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    AppIcons.imageNotSupported,
                    size: 32,
                    color: context.chroma.textTertiary,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  Text(
                    failed
                        ? l10n.failedToLoadImage
                        : l10n.remoteImageFrom(host),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.supporting.copyWith(
                      color: context.chroma.textSecondary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.s),
                  Text(
                    failed ? l10n.retry : l10n.tapToLoadImage,
                    style: AppTypography.compactLabel.copyWith(
                      color: context.chroma.accentInk,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
