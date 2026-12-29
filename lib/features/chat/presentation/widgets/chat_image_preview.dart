// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/spacing.dart';

/// A bounded single-image preview shared by ordinary and Hermes chats.
/// Gestures, semantics and viewer ownership stay with the caller.
class ChatImagePreview extends StatefulWidget {
  const ChatImagePreview({
    super.key,
    required this.provider,
    required this.cacheKey,
    required this.placeholder,
    required this.errorBuilder,
  });

  static const double maxWidth = 280;
  static const double maxHeight = 320;
  final ImageProvider<Object> provider;
  final Object cacheKey;
  final Widget placeholder;
  final ImageErrorWidgetBuilder errorBuilder;

  /// Callers that own eviction can retain this exact bounded provider.
  static ResizeImage boundedProvider(
    ImageProvider<Object> provider,
    double dpr,
  ) => ResizeImage(
    provider,
    width: (maxWidth * dpr).round(),
    height: (maxHeight * dpr).round(),
    policy: ResizeImagePolicy.fit,
    allowUpscaling: false,
  );

  @override
  State<ChatImagePreview> createState() => _ChatImagePreviewState();
}

class _ChatImagePreviewState extends State<ChatImagePreview> {
  // Sizes only: never retain plaintext bytes or decoded images in this LRU.
  static final _sizes = <Object, Size>{};
  ImageStream? _stream;
  ImageStreamListener? _listener;
  late ImageProvider<Object> _provider;
  Size? _size;
  Object? _error;
  StackTrace? _stack;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolve();
  }

  @override
  void didUpdateWidget(ChatImagePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider != widget.provider ||
        oldWidget.cacheKey != widget.cacheKey) {
      _resolve();
    }
  }

  void _resolve() {
    _detach();
    _error = null;
    _size = _sizes.remove(widget.cacheKey);
    if (_size != null) _sizes[widget.cacheKey] = _size!;
    _provider = widget.provider is ResizeImage
        ? widget.provider
        : ChatImagePreview.boundedProvider(
            widget.provider,
            MediaQuery.devicePixelRatioOf(context),
          );
    _stream = _provider.resolve(createLocalImageConfiguration(context));
    _listener = ImageStreamListener(
      (info, synchronous) {
        final size = Size(
          info.image.width / info.scale,
          info.image.height / info.scale,
        );
        info.dispose();
        _sizes.remove(widget.cacheKey);
        _sizes[widget.cacheKey] = size;
        if (_sizes.length > 256) _sizes.remove(_sizes.keys.first);
        if (synchronous) {
          _size = size;
        } else if (mounted) {
          setState(() => _size = size);
        }
      },
      onError: (Object error, StackTrace? stack) {
        AppLogger.instance.event(
          LogEvents.chatImageRenderDegraded,
          fields: {
            'entityKind': LogValue.token('chat_image_preview_stream'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
          },
          error: error,
        );
        if (mounted) {
          setState(() {
            _error = error;
            _stack = stack;
          });
        }
      },
    );
    _stream!.addListener(_listener!);
  }

  void _detach() {
    if (_listener != null) _stream?.removeListener(_listener!);
  }

  @override
  void dispose() {
    _detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      if (_error != null) {
        return ClipRRect(
          borderRadius: AppRadius.rM,
          child: widget.errorBuilder(context, _error!, _stack),
        );
      }
      final size = _size ?? const Size(280, 210);
      final ratio = size.aspectRatio.clamp(9 / 21, 21 / 9).toDouble();
      final maxWidth = math.min(
        constraints.maxWidth,
        ChatImagePreview.maxWidth,
      );
      final maxHeight = math.min(
        constraints.maxHeight,
        ChatImagePreview.maxHeight,
      );
      // The tap minimum is the sole exception to not enlarging tiny images.
      // Parent constraints take precedence if there is less than 96px to use.
      final naturalWidth = math.max(size.width, size.height * ratio);
      final width = math.min(
        math.min(maxWidth, maxHeight * ratio),
        math.max(naturalWidth, 96.0 * math.max(1.0, ratio)),
      );
      return Align(
        alignment: AlignmentDirectional.centerStart,
        widthFactor: 1,
        heightFactor: 1,
        child: ClipRRect(
          borderRadius: AppRadius.rM,
          child: Image(
            image: _provider,
            width: width,
            height: width / ratio,
            fit: ratio == size.aspectRatio ? BoxFit.contain : BoxFit.cover,
            alignment: Alignment.center,
            frameBuilder: (context, child, frame, synchronous) =>
                _size == null ? widget.placeholder : child,
            errorBuilder: (context, error, stack) {
              AppLogger.instance.event(
                LogEvents.chatImageRenderDegraded,
                fields: {
                  'entityKind': LogValue.token('chat_image_preview'),
                  'errorRuntimeType': LogValue.errorType(error),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.imageRenderFailed,
                  ),
                },
                error: error,
              );
              return widget.errorBuilder(context, error, stack);
            },
          ),
        ),
      );
    },
  );
}
