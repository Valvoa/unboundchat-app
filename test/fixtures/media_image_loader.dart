// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';

final mediaPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a7XcAAAAASUVORK5CYII=',
);

class MediaTestLoader implements ChatImageLoader {
  final calls = <String>[];
  bool fail = false;
  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async {
    calls.add(source);
    if (fail) throw StateError('synthetic');
    return ChatImageData(bytes: mediaPng, mimeType: 'image/png');
  }
}
