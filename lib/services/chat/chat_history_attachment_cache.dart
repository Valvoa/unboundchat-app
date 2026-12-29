// SPDX-License-Identifier: MIT
import '../../core/local_data/local_data_identity.dart';

/// Retain at most 32 MiB of payload strings, well below the 100 MiB per-request
/// attachment limit. Count two bytes per UTF-16 code unit conservatively, so
/// expanded base64 and extracted text cannot retain an entire large request.
const chatHistoryAttachmentCacheMaxBytes = 32 * 1024 * 1024;

/// Bounds map/key overhead even when payloads are empty.
const chatHistoryAttachmentCacheMaxEntries = 256;

/// Account and disk evidence identifying immutable attachment bytes.
typedef ChatHistoryAttachmentKey = ({
  LocalDataIdentity identity,
  int attachmentId,
  String filePath,
  int fileLength,
  int mtimeMillis,
});

/// An encoded result retains its source byte count for request limit checks.
sealed class ChatHistoryAttachmentPayload {
  /// Captures the original read size independently of the stored payload.
  const ChatHistoryAttachmentPayload({required this.byteLength});

  /// Decoded source bytes, distinct from the retained string size.
  final int byteLength;

  /// Conservative retained payload size in bytes.
  int get storedBytes;
}

/// Binary attachments ready for a provider request.
final class ChatHistoryEncodedAttachment extends ChatHistoryAttachmentPayload {
  /// Keeps an already encoded binary payload and its resolved media type.
  const ChatHistoryEncodedAttachment({
    required this.base64Data,
    required this.mimeType,
    required super.byteLength,
  });

  /// Provider-ready base64; no decoded byte buffer is retained.
  final String base64Data;

  /// Media type resolved when encoding succeeded.
  final String mimeType;

  @override
  int get storedBytes => base64Data.length * 2;
}

/// Document text ready to inline; never interchangeable with encoded bytes.
final class ChatHistoryTextAttachment extends ChatHistoryAttachmentPayload {
  /// Keeps text only after decoding or document extraction succeeds.
  const ChatHistoryTextAttachment({
    required this.text,
    required super.byteLength,
  });

  /// Extracted document content, without message-specific wrappers.
  final String text;

  @override
  int get storedBytes => text.length * 2;
}

/// Explicitly owned LRU with no file access or account lifecycle dependencies.
final class ChatHistoryAttachmentCache {
  /// Uses production bounds unless smaller test bounds are supplied.
  ChatHistoryAttachmentCache({
    this.maxBytes = chatHistoryAttachmentCacheMaxBytes,
    this.maxEntries = chatHistoryAttachmentCacheMaxEntries,
  }) : assert(maxBytes >= 0),
       assert(maxEntries >= 0);

  /// Maximum retained payload bytes.
  final int maxBytes;

  /// Maximum retained entries, including empty payloads.
  final int maxEntries;
  final _entries = <ChatHistoryAttachmentKey, ChatHistoryAttachmentPayload>{};
  int _storedBytes = 0;

  /// Current number of retained payloads.
  int get entryCount => _entries.length;

  /// Current conservative payload byte total.
  int get storedBytes => _storedBytes;

  /// A mismatched representation is a miss, not an unsafe cast.
  T? lookup<T extends ChatHistoryAttachmentPayload>(
    ChatHistoryAttachmentKey key,
  ) {
    final value = _entries[key];
    if (value is! T) return null;
    _entries.remove(key);
    _entries[key] = value;
    return value;
  }

  /// Oversized payloads leave the working set intact.
  void store(ChatHistoryAttachmentKey key, ChatHistoryAttachmentPayload value) {
    if (value.storedBytes > maxBytes || maxEntries == 0) return;
    final previous = _entries.remove(key);
    if (previous != null) _storedBytes -= previous.storedBytes;
    while (_entries.isNotEmpty &&
        (_storedBytes + value.storedBytes > maxBytes ||
            _entries.length >= maxEntries)) {
      final oldest = _entries.remove(_entries.keys.first)!;
      _storedBytes -= oldest.storedBytes;
    }
    _entries[key] = value;
    _storedBytes += value.storedBytes;
  }

  /// Releases all retained account payloads.
  void clear() {
    _entries.clear();
    _storedBytes = 0;
  }
}
