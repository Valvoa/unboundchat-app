// SPDX-License-Identifier: MIT
// Builders for sync-test payloads. Pairs with `fake_sync_server.dart`.
//
// Two flavours of [EncryptedRow] builders:
//   - [buildEncryptedRow] — deterministic stub strings; fast; suitable
//     for testing the fake itself or any test that doesn't decrypt the
//     payload.
//   - [buildEncryptedConversationRow] / [buildEncryptedMessageRow] —
//     real round-trip ciphertext via a test-initialised
//     `SyncEncryptionService`. Use these for end-to-end SyncService
//     tests where the production code decrypts the row after pull.

import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/sync/sync_encryption_service.dart';

import 'fake_sync_server.dart';
import 'mock_services.dart';
import 'test_data_builders.dart';

/// Fixed passphrase used by [initTestEncryption]. Do not ship.
const String kTestSyncPassphrase = 'test-passphrase-do-not-ship';

const _testArgon2idParameters = crypto_isolate.Argon2idParameters(
  memoryKiB: 64,
  iterations: 1,
  parallelism: 1,
);

/// Fixed 32-byte salt used by [initTestEncryption] so encrypted payloads
/// are reproducible across test runs.
final Uint8List _kTestSalt = Uint8List.fromList(
  List<int>.generate(32, (i) => i + 1),
);

/// Counter used to keep stub ciphertext / nonce strings unique within a
/// test process, so two distinct rows never collide. Reset between
/// tests if a test needs deterministic byte content.
int _stubRowSequence = 0;

/// Resets the stub-row counter. Call in `setUp` when a test asserts on
/// specific stub ciphertext bytes.
void resetStubRowSequence() => _stubRowSequence = 0;

/// Builds an [EncryptedRow] with opaque-but-deterministic content. No
/// real encryption — fast, suitable for testing the fake itself or any
/// test that doesn't need to decrypt the payload.
EncryptedRow buildEncryptedRow({
  String? syncId,
  String content = 'stub',
  bool isDeleted = false,
  int revision = 1,
  int? baseRevision,
  String? parentSyncId,
}) {
  _stubRowSequence++;
  final id = syncId ?? 'sync-id-$_stubRowSequence';
  final payload = '$content#$_stubRowSequence';
  return EncryptedRow(
    syncId: id,
    encryptedContent: base64Encode(utf8.encode(payload)),
    nonce: base64Encode(utf8.encode('nonce-$_stubRowSequence')),
    isDeleted: isDeleted,
    revision: revision,
    baseRevision: baseRevision,
    parentSyncId: parentSyncId,
  );
}

/// A pair of [EncryptedRow]s sharing the same `syncId` and the same
/// starting `revision`, representing two devices that both edited the
/// same entity offline. Push them in either order on a [FakeSyncServer]
/// to exercise the conflict path: the second push (same revision) wins
/// last-write-wins; pushing one with a *lower* revision after the other
/// surfaces a `conflict` rejection.
({EncryptedRow deviceA, EncryptedRow deviceB}) buildConflictPair({
  SyncEntityType type = SyncEntityType.conversation,
  String? syncId,
  int sharedRevision = 1,
  String? parentSyncId,
}) {
  final id = syncId ?? 'conflict-${++_stubRowSequence}';
  final a = EncryptedRow(
    syncId: id,
    encryptedContent: base64Encode(utf8.encode('device-A payload for $id')),
    nonce: base64Encode(utf8.encode('nonce-A-$id')),
    revision: sharedRevision,
    parentSyncId: type.hasParent ? (parentSyncId ?? 'parent-$id') : null,
  );
  final b = EncryptedRow(
    syncId: id,
    encryptedContent: base64Encode(utf8.encode('device-B payload for $id')),
    nonce: base64Encode(utf8.encode('nonce-B-$id')),
    revision: sharedRevision,
    parentSyncId: type.hasParent ? (parentSyncId ?? 'parent-$id') : null,
  );
  return (deviceA: a, deviceB: b);
}

/// Inserts a `sync_state` cursor row for [entityType], so a test can
/// pre-seed the local "last successful pull" timestamp before invoking
/// SyncService.
///
/// Uses the existing in-memory Drift database from [createTestDatabase].
Future<void> insertTestSyncCursor(
  AppDatabase db, {
  required String entityType,
  required DateTime lastSyncAt,
  String? lastSyncCursor,
}) async {
  await db
      .into(db.syncState)
      .insertOnConflictUpdate(
        SyncStateCompanion.insert(
          entityType: entityType,
          lastSyncAt: Value(lastSyncAt),
          lastSyncCursor: Value(lastSyncCursor),
        ),
      );
}

/// Creates a fully-initialised [SyncEncryptionService] using
/// [kTestSyncPassphrase] and a fixed salt. The secure-storage backend
/// is a mocktail mock with an in-memory Map so calls to `write`/`read`
/// behave like a real store without touching the platform's secure
/// storage.
///
/// Use this when you need a service that can produce real encrypted
/// payloads (via [buildEncryptedConversationRow] etc.) and where the
/// production code will later decrypt them with the same key.
Future<SyncEncryptionService> initTestEncryption() async {
  final storage = MockSecureStorageService();
  final store = <String, String>{};
  when(() => storage.read(any())).thenAnswer((inv) async {
    return store[inv.positionalArguments[0] as String];
  });
  when(() => storage.write(any(), any())).thenAnswer((inv) async {
    store[inv.positionalArguments[0] as String] =
        inv.positionalArguments[1] as String;
  });
  when(() => storage.delete(any())).thenAnswer((inv) async {
    store.remove(inv.positionalArguments[0] as String);
  });

  final service = createTestEncryptionService(secureStorage: storage);
  await service.initializeWithPassphrase(kTestSyncPassphrase, _kTestSalt);
  return service;
}

/// Creates an uninitialized notifier backed by a test-scoped container.
SyncEncryptionService createTestEncryptionService({
  SecureStorageService? secureStorage,
}) {
  final provider = NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
    () => SyncEncryptionService(
      secureStorage: secureStorage,
      argon2idParameters: _testArgon2idParameters,
    ),
  );
  final container = ProviderContainer();
  return container.read(provider.notifier);
}

/// Encrypts a `Conversation` payload through [enc] and wraps it as an
/// [EncryptedRow] for pushing to a [FakeSyncServer]. The returned row
/// can be decrypted by the same `SyncEncryptionService` instance (or
/// by any service initialised with the same passphrase + salt).
Future<EncryptedRow> buildEncryptedConversationRow(
  SyncEncryptionService enc, {
  String? syncId,
  String title = 'Test conversation',
  int revision = 1,
  int? baseRevision,
  String? folderSyncId,
  String ownerUserId = 'user-abc',
}) async {
  final rowSyncId = syncId ?? 'conv-${++_stubRowSequence}';
  final conversation = buildTestConversation(title: title);
  final encrypted = await enc.encryptConversation(
    conversation,
    context: SyncCiphertextContext(
      ownerUserId: ownerUserId,
      recordType: 'sync_conversations',
      recordId: rowSyncId,
      revision: revision,
    ),
    folderSyncId: folderSyncId,
  );
  return EncryptedRow(
    syncId: rowSyncId,
    encryptedContent: encrypted.encryptedContent,
    nonce: encrypted.nonce,
    revision: revision,
    baseRevision: baseRevision,
  );
}

/// Encrypts a `Message` payload through [enc] and wraps it. The
/// resulting row references its parent conversation via
/// [conversationSyncId] so the fake's FK check passes.
Future<EncryptedRow> buildEncryptedMessageRow(
  SyncEncryptionService enc, {
  required String conversationSyncId,
  String? syncId,
  String role = 'user',
  String content = 'Hello',
  int revision = 1,
  String ownerUserId = 'user-abc',
}) async {
  final rowSyncId = syncId ?? 'msg-${++_stubRowSequence}';
  final message = buildTestMessage(
    role: role == 'user'
        ? MessageRole.user
        : role == 'assistant'
        ? MessageRole.assistant
        : MessageRole.system,
    content: content,
  );
  final encrypted = await enc.encryptMessage(
    message,
    context: SyncCiphertextContext(
      ownerUserId: ownerUserId,
      recordType: 'sync_messages',
      recordId: rowSyncId,
      revision: revision,
    ),
  );
  return EncryptedRow(
    syncId: rowSyncId,
    encryptedContent: encrypted.encryptedContent,
    nonce: encrypted.nonce,
    revision: revision,
    parentSyncId: conversationSyncId,
  );
}
