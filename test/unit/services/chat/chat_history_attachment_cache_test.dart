// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/chat/chat_history_attachment_cache.dart';

ChatHistoryAttachmentKey key({
  LocalDataIdentity identity = const LocalDataIdentity.guest(),
  int id = 1,
  int length = 3,
  int mtime = 1,
}) => (
  identity: identity,
  attachmentId: id,
  filePath: '/attachment',
  fileLength: length,
  mtimeMillis: mtime,
);

void main() {
  const payload = ChatHistoryEncodedAttachment(
    base64Data: 'YWJj',
    mimeType: 'image/png',
    byteLength: 3,
  );

  test('same evidence hits; changed length or mtime misses', () {
    final cache = ChatHistoryAttachmentCache();
    cache.store(key(), payload);
    expect(cache.lookup<ChatHistoryEncodedAttachment>(key()), same(payload));
    expect(cache.lookup<ChatHistoryEncodedAttachment>(key(length: 4)), isNull);
    expect(cache.lookup<ChatHistoryEncodedAttachment>(key(mtime: 2)), isNull);
    expect(cache.lookup<ChatHistoryTextAttachment>(key()), isNull);
  });

  test('another account cannot hit the same row and path', () {
    final cache = ChatHistoryAttachmentCache();
    cache.store(key(), payload);
    expect(
      cache.lookup<ChatHistoryEncodedAttachment>(
        key(identity: LocalDataIdentity.authenticated('other')),
      ),
      isNull,
    );
  });

  test('byte budget evicts LRU; oversized entries leave cache alone', () {
    final cache = ChatHistoryAttachmentCache(maxBytes: 16);
    cache.store(key(), payload);
    cache.store(key(id: 2), payload);
    cache.lookup<ChatHistoryEncodedAttachment>(key());
    cache.store(key(id: 3), payload);
    expect(cache.lookup<ChatHistoryEncodedAttachment>(key(id: 2)), isNull);
    expect(cache.lookup<ChatHistoryEncodedAttachment>(key()), same(payload));
    cache.store(
      key(id: 4),
      const ChatHistoryTextAttachment(
        text: 'too large for this cache',
        byteLength: 24,
      ),
    );
    expect(cache.entryCount, 2);
    expect(cache.storedBytes, 16);
    expect(
      cache.lookup<ChatHistoryEncodedAttachment>(key(id: 3)),
      same(payload),
    );
  });

  test('entry cap and clear bound even empty payloads', () {
    final cache = ChatHistoryAttachmentCache(maxEntries: 1);
    cache.store(key(), payload);
    cache.store(key(id: 2), payload);
    expect(cache.entryCount, 1);
    expect(cache.lookup<ChatHistoryEncodedAttachment>(key()), isNull);
    cache.clear();
    expect(cache.entryCount, 0);
    expect(cache.storedBytes, 0);
  });
}
