// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../services/tools/public_image_loader.dart';

final chatImageLoaderProvider = Provider<ChatImageLoader>(
  (_) => GuardedChatImageLoader(),
);

/// Shared result passed to image presentation code after all safety checks.
class ChatImageData {
  const ChatImageData({required this.bytes, required this.mimeType});

  final Uint8List bytes;
  final String mimeType;
}

/// Shared cancellation signal for image widget lifecycles.
class ChatImageLoadCancellation {
  final PublicImageLoadCancellation _delegate = PublicImageLoadCancellation();

  bool get isCancelled => _delegate.isCancelled;

  void cancel() => _delegate.cancel();
}

/// Keeps presentation code independent from the service implementation.
abstract interface class ChatImageLoader {
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  });
}

class GuardedChatImageLoader implements ChatImageLoader {
  GuardedChatImageLoader({PublicImageLoader? loader})
    : _loader = loader ?? PublicImageLoader();

  final PublicImageLoader _loader;

  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async {
    final image = await _loader.load(
      source,
      cachedBytes: cachedBytes,
      cancellation: cancellation?._delegate,
    );
    return ChatImageData(bytes: image.bytes, mimeType: image.mimeType);
  }
}
