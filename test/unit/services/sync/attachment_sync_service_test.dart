// SPDX-License-Identifier: MIT
// Tests for AttachmentSyncService.
//
// Approach: real AppDatabase (in-memory) + real SyncEncryptionService
// (via initTestEncryption — fixed passphrase + salt so payloads are
// reproducible) + FakeSyncServer + FakeSupabaseAdapter. The adapter's
// presigned-S3 test backend translates the production sign/HTTP contract into
// the fake's per-user object map; the `.from('sync_*')` adapters cover the
// metadata reads/writes. A tempfs-backed
// PathProviderPlatform makes `AppDirectories.getAttachmentsDirectory()`
// return a real on-disk path so the service can read and write
// attachment bytes without touching the host filesystem.
//
// Test scope:
//   • AttachmentSyncService.syncAttachments does NOT consult
//     SyncAuthService.getAttachmentSyncEnabled() — that toggle is
//     enforced one level up, in SyncService, before calling into the
//     attachment service. The "per-device toggle halts both
//     directions" test therefore belongs in the SyncService test file,
//     not here; it is intentionally omitted.
//   • Each metadata upsert is a single-row batch, so the FakeServer's
//     `networkDropMidBatch` failure (which drops mid-iteration in a
//     multi-row batch) never fires against attachment metadata. To
//     model a transient upload failure the test injects
//     `FakeFailure.authExpired`, which the fake consumes via
//     `_ensureAuthed()` on the next storage call and surfaces as a
//     `FakeAuthException`. Production catches it inside the per-
//     attachment try/catch, logs a warning, and continues; the next
//     run picks up where it left off.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart'
    show DioException, DioExceptionType, RequestOptions;
import 'package:drift/drift.dart' show ApplyInterceptor, Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/settings/data/providers/settings_privacy_controller.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:sentry_flutter/sentry_flutter.dart' as sentry;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbound_platform/src/diagnostics_privacy.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/analytics/telemetry_token_bucket.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/core/utils/attachment_storage_path.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart'
    show EntitlementDecision;
import 'package:unboundchat/services/sync/attachment_download_failure.dart';
import 'package:unboundchat/services/sync/attachment_part_file_manager.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/attachment_sync_operation.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/realtime_sync_trigger.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/sync/supabase_storage_blob_store.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart'
    show SyncAuthService, SyncCiphertextMigrationDisposition;
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/attachment_sync_orchestrator.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/realtime_subscription.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_progress_reporter.dart';
import 'package:unboundchat/services/sync/sync_pipeline/post_sync_hooks.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_log.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart' as sync;

import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/settings_account_authority.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

import 'held_attachment_sql.dart';

part 'attachment_download_regressions.dart';
part 'attachment_safe_name_regressions.dart';
part 'attachment_cycle_regressions.dart';

class _DiagnosticBattery extends Mock implements BatteryService {}

class _DiagnosticPull extends Mock implements PullPipeline {}

class _DiagnosticRealtime extends Mock implements RealtimeSubscription {}

class _DiagnosticProgress extends Mock implements SyncProgressReporter {}

class _DiagnosticState extends Mock implements SyncStateMachine {}

class _DiagnosticHealth extends Mock implements SyncHealthMonitor {}

class _MockBlobFunctions extends Mock implements FunctionsClient {}

class _MockAttachmentAuthClient extends Mock implements GoTrueClient {}

class _AttachmentSessionAdapter extends FakeSupabaseAdapter {
  _AttachmentSessionAdapter(super.client);

  GoTrueClient? authOverride;

  @override
  GoTrueClient get auth => authOverride ?? super.auth;
}

enum _AttachmentPutChange {
  none,
  session,
  resetProbe,
  generation,
  eraseGeneration,
}

mixin _GenerationForwarding implements GenerationRemoteBlobStore {
  RemoteBlobStore get delegate;
  GenerationRemoteBlobStore get generationDelegate =>
      delegate as GenerationRemoteBlobStore;

  @override
  Future<String> putGenerationObject(
    String logicalKey,
    Uint8List bytes, {
    required int resetGeneration,
    String contentType = 'application/octet-stream',
  }) => generationDelegate.putGenerationObject(
    logicalKey,
    bytes,
    resetGeneration: resetGeneration,
    contentType: contentType,
  );

  @override
  Future<RemoteBlobCleanupReceipt> forgetWorkspaceHistory(String syncId) =>
      generationDelegate.forgetWorkspaceHistory(syncId);

  @override
  Future<int> getCleanupPendingCount() =>
      generationDelegate.getCleanupPendingCount();
}

class _FailOnceDeleteBlobStore
    with _GenerationForwarding
    implements RemoteBlobStore {
  _FailOnceDeleteBlobStore(this.delegate);

  @override
  final RemoteBlobStore delegate;
  bool _shouldFailDelete = true;

  @override
  Future<bool> ensureAvailable() => delegate.ensureAvailable();

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) =>
      delegate.getObject(key, expectedSize: expectedSize);

  @override
  Future<List<String>> listObjectKeys({required String prefix}) {
    return delegate.listObjectKeys(prefix: prefix);
  }

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) {
    return delegate.putObject(key, bytes, contentType: contentType);
  }

  @override
  Future<void> deleteObjects(List<String> keys) {
    if (_shouldFailDelete) {
      _shouldFailDelete = false;
      throw RemoteBlobStoreException('Injected delete failure');
    }
    return delegate.deleteObjects(keys);
  }
}

class _FailFirstPutBlobStore
    with _GenerationForwarding
    implements RemoteBlobStore {
  _FailFirstPutBlobStore(this.delegate, {this.failure, this.failureStackTrace});

  final Object? failure;
  final StackTrace? failureStackTrace;

  Never _throwFailure() => Error.throwWithStackTrace(
    failure ??
        RemoteBlobStoreException.typed(
          'Injected upload failure',
          subtype: RemoteBlobStoreFailureSubtype.network,
          isRetriable: true,
        ),
    failureStackTrace ?? StackTrace.current,
  );

  @override
  final RemoteBlobStore delegate;
  bool _shouldFailPut = true;

  @override
  Future<bool> ensureAvailable() => delegate.ensureAvailable();

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) =>
      delegate.getObject(key, expectedSize: expectedSize);

  @override
  Future<List<String>> listObjectKeys({required String prefix}) {
    return delegate.listObjectKeys(prefix: prefix);
  }

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) {
    if (_shouldFailPut) {
      _shouldFailPut = false;
      _throwFailure();
    }
    return delegate.putObject(key, bytes, contentType: contentType);
  }

  @override
  Future<String> putGenerationObject(
    String logicalKey,
    Uint8List bytes, {
    required int resetGeneration,
    String contentType = 'application/octet-stream',
  }) {
    if (_shouldFailPut) {
      _shouldFailPut = false;
      _throwFailure();
    }
    return generationDelegate.putGenerationObject(
      logicalKey,
      bytes,
      resetGeneration: resetGeneration,
      contentType: contentType,
    );
  }

  @override
  Future<void> deleteObjects(List<String> keys) {
    return delegate.deleteObjects(keys);
  }
}

class _UnavailableBlobStore
    with _GenerationForwarding
    implements RemoteBlobStore {
  _UnavailableBlobStore(this.delegate);

  @override
  final RemoteBlobStore delegate;

  @override
  Future<bool> ensureAvailable() async => false;

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) {
    return delegate.getObject(key, expectedSize: expectedSize);
  }

  @override
  Future<List<String>> listObjectKeys({required String prefix}) {
    return delegate.listObjectKeys(prefix: prefix);
  }

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) {
    return delegate.putObject(key, bytes, contentType: contentType);
  }

  @override
  Future<void> deleteObjects(List<String> keys) {
    return delegate.deleteObjects(keys);
  }
}

class _TrackingBlobStore with _GenerationForwarding implements RemoteBlobStore {
  _TrackingBlobStore(
    this.delegate,
    this.writeLog, {
    this.afterRead,
    this.beforePut,
    this.afterPut,
  });

  @override
  final RemoteBlobStore delegate;
  final List<String> writeLog;
  final FutureOr<void> Function()? afterRead;
  final FutureOr<void> Function()? beforePut;
  final FutureOr<void> Function()? afterPut;

  @override
  Future<bool> ensureAvailable() => delegate.ensureAvailable();

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) async {
    final bytes = await delegate.getObject(key, expectedSize: expectedSize);
    await afterRead?.call();
    return bytes;
  }

  @override
  Future<List<String>> listObjectKeys({required String prefix}) =>
      delegate.listObjectKeys(prefix: prefix);

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) {
    writeLog.add('put:$key');
    return delegate.putObject(key, bytes, contentType: contentType);
  }

  @override
  Future<String> putGenerationObject(
    String logicalKey,
    Uint8List bytes, {
    required int resetGeneration,
    String contentType = 'application/octet-stream',
  }) async {
    await beforePut?.call();
    final key = await generationDelegate.putGenerationObject(
      logicalKey,
      bytes,
      resetGeneration: resetGeneration,
      contentType: contentType,
    );
    writeLog.add('put:$key');
    await afterPut?.call();
    return key;
  }

  @override
  Future<void> deleteObjects(List<String> keys) {
    writeLog.add('delete:${keys.join(',')}');
    return delegate.deleteObjects(keys);
  }
}

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);
  final String root;

  String _ensure(String name) {
    final d = Directory(p.join(root, name));
    if (!d.existsSync()) d.createSync(recursive: true);
    return d.path;
  }

  @override
  Future<String?> getApplicationSupportPath() async => _ensure('support');
  @override
  Future<String?> getApplicationDocumentsPath() async => _ensure('docs');
  @override
  Future<String?> getApplicationCachePath() async => _ensure('cache');
  @override
  Future<String?> getTemporaryPath() async => _ensure('tmp');
  @override
  Future<String?> getDownloadsPath() async => _ensure('downloads');
  @override
  Future<String?> getLibraryPath() async => _ensure('lib');
  @override
  Future<String?> getExternalStoragePath() async => _ensure('external');
  @override
  Future<List<String>?> getExternalCachePaths() async => [_ensure('extcache')];
  @override
  Future<List<String>?> getExternalStoragePaths({
    StorageDirectory? type,
  }) async => [_ensure('extstorage')];
}

/// Bundle of test-scoped fixtures so individual tests stay short.
class _Sut {
  _Sut({
    required this.service,
    required this.db,
    required this.server,
    required this.client,
    required this.encryption,
    required this.auth,
    required this.adapter,
    required this.primaryBlobStore,
    required this.tempRoot,
    required this.attachmentsDir,
  });

  final AttachmentSyncService service;
  final AppDatabase db;
  final FakeSyncServer server;
  final FakeSyncServerClient client;
  final SyncEncryptionService encryption;
  final MockSyncAuthService auth;
  final FakeSupabaseAdapter adapter;
  final RemoteBlobStore primaryBlobStore;
  final Directory tempRoot;
  final Directory attachmentsDir;
}

/// Build a SUT with the auth mock pre-stubbed for the authenticated +
/// encryption-ready happy-path. Individual tests override before use.
Future<_Sut> _buildSut({
  String userId = 'user-1',
  AppDatabase? database,
  bool authenticated = true,
  bool Function()? canUpload,
  bool failFirstBlobDelete = false,
  bool failFirstBlobPut = false,
  bool blobStoreAvailable = true,
  bool useDefaultBlobStores = false,
  SyncTimeouts timeouts = const SyncTimeouts(),
  SyncEncryptionService? preparedEncryption,
  DateTime Function()? now,
  Future<PackageInfo> Function()? packageInfoLoader,
  String? Function()? currentUserId,
  RemoteBlobStore Function(RemoteBlobStore)? wrapBlobStore,
  RemoteBlobStore Function(RemoteBlobStore)? wrapLegacyBlobStore,
  FakeSupabaseAdapter Function(FakeSyncServerClient)? createAdapter,
}) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tempRoot = Directory.systemTemp.createTempSync('att_sync_test_');
  AppDirectories.clearCache();
  PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);

  final db = database ?? createTestDatabase();
  final encryption = preparedEncryption ?? await initTestEncryption();
  final server = FakeSyncServer.entitled();
  final client = server.newClient(userId: userId);
  final adapter =
      createAdapter?.call(client) ??
      FakeSupabaseAdapter(client, userEmail: '$userId@test.com');
  final productionStore = adapter.createPresignedS3BlobStore();
  final legacyStore = SupabaseStorageBlobStore(adapter);
  final RemoteBlobStore fallibleBlobStore = failFirstBlobDelete
      ? _FailOnceDeleteBlobStore(productionStore)
      : failFirstBlobPut
      ? _FailFirstPutBlobStore(productionStore)
      : productionStore;
  final blobStore = blobStoreAvailable
      ? fallibleBlobStore
      : _UnavailableBlobStore(fallibleBlobStore);

  final auth = MockSyncAuthService();
  when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
  when(() => auth.isAuthenticated).thenReturn(authenticated);
  when(() => auth.userId).thenReturn(authenticated ? userId : null);
  when(() => auth.ensureCurrentResetGeneration()).thenAnswer((_) async => true);

  final service = AttachmentSyncService(
    db: db,
    canUpload: canUpload,
    encryption: encryption,
    auth: auth,
    supabase: adapter,
    blobStore: useDefaultBlobStores
        ? null
        : (wrapBlobStore?.call(blobStore) ?? blobStore),
    legacyBlobStore: useDefaultBlobStores
        ? null
        : (wrapLegacyBlobStore?.call(legacyStore) ?? legacyStore),
    timeouts: timeouts,
    now: now,
    packageInfoLoader: packageInfoLoader,
    ownershipGuard: currentUserId == null
        ? null
        : SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated(userId),
            currentSupabaseUserId: currentUserId,
          ),
  );

  return _Sut(
    service: service,
    db: db,
    server: server,
    client: client,
    encryption: encryption,
    auth: auth,
    adapter: adapter,
    primaryBlobStore: productionStore,
    tempRoot: tempRoot,
    attachmentsDir: await AppDirectories.getAttachmentsDirectory(
      identity: const LocalDataIdentity.guest(),
    ),
  );
}

/// Tear down a SUT cleanly.
Future<void> _tearDownSut(_Sut sut) async {
  await sut.db.close();
  AppDirectories.clearCache();
  if (sut.tempRoot.existsSync()) {
    sut.tempRoot.deleteSync(recursive: true);
  }
}

/// Seed a conversation + message in both the local Drift DB and the
/// FakeSyncServer (which enforces FK on attachment pushes), returning
/// the local message row so callers can attach files to it.
Future<Message> _seedConversationAndMessage(
  _Sut sut, {
  String convSyncId = 'conv-1',
  String msgSyncId = 'msg-1',
}) async {
  final conv = await insertTestConversation(sut.db, syncId: convSyncId);
  final msg = await insertTestMessage(
    sut.db,
    conversationId: conv.id,
    syncId: msgSyncId,
  );
  await sut.client.push(
    type: SyncEntityType.conversation,
    batch: [buildEncryptedRow(syncId: convSyncId)],
  );
  await sut.client.push(
    type: SyncEntityType.message,
    batch: [buildEncryptedRow(syncId: msgSyncId, parentSyncId: convSyncId)],
  );
  return msg;
}

/// Write a real file at [path] with [bytes], creating parent dirs.
Future<void> _writeLocalFile(String path, List<int> bytes) async {
  final f = File(path);
  await f.parent.create(recursive: true);
  await f.writeAsBytes(bytes);
}

Future<void> _seedPendingLocalAttachment(
  _Sut sut, {
  String fileName = 'pending.bin',
  Message? parent,
}) async {
  final message = parent ?? await _seedConversationAndMessage(sut);
  final filePath = p.join(sut.attachmentsDir.path, fileName);
  await _writeLocalFile(filePath, const [1, 2, 3, 4]);
  await sut.db
      .into(sut.db.attachments)
      .insert(
        AttachmentsCompanion.insert(
          messageId: message.id,
          filePath: filePath,
          fileName: fileName,
          type: AttachmentType.document,
          fileSize: 4,
        ),
      );
}

const _tinySyncTimeouts = SyncTimeouts(
  read: Duration(milliseconds: 10),
  write: Duration(milliseconds: 10),
  cycle: Duration(milliseconds: 10),
);

Future<T> _neverCompletes<T>() => Completer<T>().future;

/// Seed an encrypted remote attachment metadata row and, by default, its blob.
Future<void> _seedRemoteAttachment(
  _Sut sut, {
  required String syncId,
  String messageSyncId = 'msg-1',
  String? storagePath,
  String fileName = 'photo.jpg',
  AttachmentType type = AttachmentType.image,
  String? mimeType = 'image/jpeg',
  Uint8List? originalBytes,
  bool uploadBlob = true,
}) async {
  final bytes =
      originalBytes ?? Uint8List.fromList(List<int>.generate(24, (i) => i));
  final path = storagePath ?? 'user-1/$syncId/file.bin';

  if (uploadBlob) {
    final encryptedFile = await sut.encryption.encryptAttachmentData(bytes);
    final nonceBytes = base64.decode(encryptedFile.nonce);
    final contentBytes = Uint8List.fromList(
      encryptedFile.encryptedContent.codeUnits,
    );
    final combined = Uint8List(nonceBytes.length + contentBytes.length)
      ..setRange(0, nonceBytes.length, nonceBytes)
      ..setRange(
        nonceBytes.length,
        nonceBytes.length + contentBytes.length,
        contentBytes,
      );
    await sut.primaryBlobStore.putObject(path, combined);
  }

  final encryptedMeta = await sut.encryption.encryptAttachmentMetadata(
    fileName: fileName,
    type: type.name,
    fileSize: bytes.length,
    mimeType: mimeType,
  );

  await sut.adapter.from('sync_attachments').upsert({
    'user_id': 'user-1',
    'sync_id': syncId,
    'message_sync_id': messageSyncId,
    'encrypted_metadata': encryptedMeta.encryptedContent,
    'nonce': encryptedMeta.nonce,
    'storage_path': path,
    'file_size': bytes.length,
    'is_deleted': false,
    'revision': 1,
  });
}

const _downloadStages = ['download', 'decrypt', 'verify', 'write', 'db'];
const _downloadCodes = [
  AppErrorCode.attachmentDownloadFailed,
  AppErrorCode.attachmentDecryptFailed,
  AppErrorCode.attachmentMetadataInvalid,
  AppErrorCode.attachmentWriteFailed,
  AppErrorCode.attachmentDatabaseFailed,
  AppErrorCode.attachmentBlobPathInvalid,
  AppErrorCode.attachmentBlobTruncated,
  AppErrorCode.attachmentSizeMismatch,
  AppErrorCode.attachmentCiphertextPolicyUnclassified,
  AppErrorCode.syncEncryptionFailureUnclassified,
  AppErrorCode.cryptoIsolateUnavailable,
  AppErrorCode.attachmentDownloadUnavailable,
  AppErrorCode.attachmentDownloadAuthRequired,
  AppErrorCode.attachmentDownloadOutcomeUnknown,
  AppErrorCode.attachmentDownloadRateLimited,
  AppErrorCode.attachmentDownloadHttpRejected,
  AppErrorCode.attachmentDownloadServiceFailed,
  AppErrorCode.remoteBlobFailureUnclassified,
  AppErrorCode.remoteBlobSignOutcomeUnknown,
  AppErrorCode.remoteBlobSignContractInvalid,
  AppErrorCode.remoteBlobNetworkOutcomeUnknown,
];

void main() {
  for (final dispatched in [false, true]) {
    test(
      'same-generation remote metadata departure probe dispatched=$dispatched',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final committed = Completer<void>();
        final workSettled = Completer<void>();
        var metadataRequests = 0;
        final sut = await _buildSut(
          wrapBlobStore: !dispatched
              ? (store) => _TrackingBlobStore(
                  store,
                  [],
                  afterPut: () {
                    entered.complete();
                    return release.future;
                  },
                )
              : null,
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedPendingLocalAttachment(sut);
        sut.adapter.onUpsertPayload = (table, rows) async {
          if (table != 'sync_attachments') return;
          metadataRequests++;
          final row = rows.single;
          expect(row['user_id'], 'user-1');
          expect(row['storage_path'], startsWith('user-1/.sync-generation/0/'));
          if (dispatched) {
            entered.complete();
            await release.future;
          }
        };
        sut.adapter.afterUpsert = (table) {
          if (table == 'sync_attachments') committed.complete();
        };
        final operation = AttachmentSyncOperation(() => true, 'metadata');
        final phase = operation.run(() async {
          try {
            await sut.service.syncAttachments();
          } finally {
            workSettled.complete();
          }
        });
        final cancelled = expectLater(
          phase,
          throwsA(same(AttachmentSyncOperation.cancelled)),
        );
        Future<List<Map<String, dynamic>>> rows() =>
            sut.adapter.from('sync_attachments').select('user_id,storage_path');
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          expect(metadataRequests, dispatched ? 1 : 0);
          final timeout = Stopwatch()..start();
          var departed = false;
          final stop = operation.stop().then((_) => departed = true);
          expect(await rows(), isEmpty);
          expect(departed, isFalse);
          await stop;
          expect(
            timeout.elapsed,
            greaterThanOrEqualTo(const Duration(seconds: 2)),
          );
          await cancelled;
          expect(await rows(), isEmpty);
          expect(committed.isCompleted, isFalse);
          expect(workSettled.isCompleted, isFalse);
          debugPrint(
            'metadata owner=user-1 generation=0 dispatched=$dispatched '
            'caller_released_ms=${timeout.elapsedMilliseconds} remote_rows_at_release=0',
          );
        } finally {
          release.complete();
          await cancelled;
          await workSettled.future;
        }
        final remote = await rows();
        expect(metadataRequests, dispatched ? 1 : 0);
        expect(committed.isCompleted, dispatched);
        expect(remote, hasLength(dispatched ? 1 : 0));
        expect(sut.client.userId, 'user-1');
        expect(sut.client.resetGeneration, 0);
        debugPrint(
          'metadata owner=user-1 generation=0 dispatched=$dispatched '
          'remote_rows_after_endpoint_release=${remote.length}',
        );
      },
    );
  }

  for (final afterCommit in [false, true]) {
    test(
      'download rename and native SQL commit afterCommit=$afterCommit',
      () async {
        final held = HeldAttachmentSql(
          'INSERT INTO "attachments"',
          holdSavepoint: afterCommit,
          trackOnlyTarget: true,
        );
        final sut = await _buildSut(
          database: AppDatabase.forTesting(
            NativeDatabase.memory().interceptWith(held),
          ),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        const syncId = 'ready-to-rename';
        await _seedRemoteAttachment(sut, syncId: syncId);
        final file = File(
          AttachmentStoragePath.forAttachment(
            sut.attachmentsDir.path,
            attachmentId: syncId,
            fileName: 'photo.jpg',
          ),
        );
        held.armed = true;
        final operation = AttachmentSyncOperation(() => true, 'rename-sql');
        final settled = Completer<void>();
        final phase = operation.run(() async {
          try {
            await sut.service.syncAttachments(allowUploads: false);
          } finally {
            settled.complete();
          }
        });
        final cancelled = expectLater(
          phase,
          throwsA(same(AttachmentSyncOperation.cancelled)),
        );
        try {
          await held.entered.future.timeout(const Duration(seconds: 5));
          expect(await file.exists(), afterCommit);
          expect(held.commits, afterCommit ? 1 : 0);
          await operation.stop();
          await cancelled;
          expect(settled.isCompleted, isFalse);
        } finally {
          if (!operation.isStopping && !settled.isCompleted) {
            await operation.stop();
          }
          held.release.complete();
          await cancelled;
          await settled.future;
        }
        final rows = await sut.db.select(sut.db.attachments).get();
        expect(rows, hasLength(afterCommit ? 1 : 0));
        expect(await file.exists(), afterCommit);
        expect(held.rollbacks, afterCommit ? 0 : 1);
        expect(
          await sut.attachmentsDir
              .list()
              .where((entry) => entry.path.endsWith('.part'))
              .toList(),
          isEmpty,
        );
      },
    );
  }

  test(
    'automatic attachment retry restores the recovered parent bookmark queue',
    () async {
      final held = HeldAttachmentSql('INSERT INTO "sync_queue"');
      final sut = await _buildSut(
        database: AppDatabase.forTesting(
          NativeDatabase.memory().interceptWith(held),
        ),
      );
      addTearDown(() => _tearDownSut(sut));
      const parentId = 'older-parent';
      const messageId = 'older-child';
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          await buildEncryptedConversationRow(
            sut.encryption,
            syncId: parentId,
            title: 'Older parent',
          ),
        ],
      );
      final encrypted = await sut.encryption.encryptMessage(
        buildTestMessage(role: MessageRole.assistant),
      );
      await sut.client.push(
        type: SyncEntityType.message,
        batch: [
          EncryptedRow(
            syncId: messageId,
            parentSyncId: parentId,
            encryptedContent: encrypted.encryptedContent,
            nonce: encrypted.nonce,
          ),
        ],
      );
      await sut.db
          .into(sut.db.conversationPreferences)
          .insert(
            ConversationPreferencesCompanion.insert(
              identity: '["conversation","$parentId"]',
              syncId: 'favorite',
              isBookmarked: true,
              editedAtMicros: 1,
            ),
          );
      await _seedRemoteAttachment(
        sut,
        syncId: 'retry-attachment',
        messageSyncId: messageId,
      );
      final state = SyncStateMachine(
        SentryService(analytics: AnalyticsService()),
      );
      addTearDown(state.dispose);
      final queue = SyncQueueManager(sut.db);
      final pull = PullPipeline(
        db: sut.db,
        encryption: sut.encryption,
        auth: sut.auth,
        queueManager: queue,
        supabase: sut.adapter,
        cursors: CursorManager(sut.db),
        state: state,
      );
      final battery = _DiagnosticBattery();
      when(
        () => battery.lastKnownInfo,
      ).thenReturn(const BatteryInfo(isAvailable: false));
      final orchestrator = AttachmentSyncOrchestrator(
        db: sut.db,
        supabase: sut.adapter,
        auth: sut.auth,
        encryption: sut.encryption,
        batteryService: battery,
        realtime: _DiagnosticRealtime(),
        pull: pull,
        attachmentSyncService: sut.service,
      )..setEnabled(true);

      held.armed = true;
      final cancelled = expectLater(
        orchestrator.runForRealtime(runId: 'first'),
        throwsA(same(AttachmentSyncOperation.cancelled)),
      );
      try {
        await held.entered.future.timeout(const Duration(seconds: 5));
        await orchestrator.stop();
        await cancelled;
      } finally {
        held.release.complete();
        await cancelled;
      }
      expect(await queue.getPendingOperations(), isEmpty);
      expect(held.rollbacks, greaterThan(0));
      final retried = await orchestrator.runForRealtime(runId: 'retry');
      expect(retried.transfers?.downloadedCount, 1);
      final parent = await sut.db.select(sut.db.conversations).getSingle();
      expect(parent.isBookmarked, isTrue);
      expect(parent.pendingSync, isTrue);
      expect((await queue.getPendingOperations()).single.syncId, parentId);
    },
  );

  for (final (kind, retire) in [
    ('insert', true),
    ('repair', true),
    ('adopt', true),
    ('adopt-savepoint', true),
    ('insert', false),
    ('repair', false),
    ('adopt', false),
  ]) {
    test(
      'existing file SQL $kind settles before departure or rolls back, retire=$retire',
      () async {
        final held = HeldAttachmentSql(
          kind == 'insert'
              ? 'INSERT INTO "attachments"'
              : 'UPDATE "attachments"',
          holdSavepoint: kind == 'adopt-savepoint',
        );
        final sut = await _buildSut(
          database: AppDatabase.forTesting(
            NativeDatabase.memory().interceptWith(held),
          ),
        );
        addTearDown(() => _tearDownSut(sut));
        final msg = await _seedConversationAndMessage(sut);
        const syncId = 'att-disk';
        final localPath = p.join(sut.attachmentsDir.path, '$syncId-disk.jpg');
        final adopting = kind.startsWith('adopt');
        final oldPath = adopting
            ? localPath
            : p.join(sut.attachmentsDir.path, 'missing.jpg');
        if (kind != 'insert') {
          await sut.db
              .into(sut.db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: msg.id,
                  filePath: oldPath,
                  fileName: 'legacy.jpg',
                  type: AttachmentType.image,
                  fileSize: 1,
                  syncId: Value(adopting ? null : syncId),
                ),
              );
        }
        final before = await sut.db.select(sut.db.attachments).get();
        await _writeLocalFile(localPath, [1, 2, 3, 4]);
        await _seedRemoteAttachment(
          sut,
          syncId: syncId,
          fileName: 'disk.jpg',
          originalBytes: Uint8List.fromList([1, 2, 3, 4]),
          uploadBlob: false,
        );
        held.armed = true;
        final operation = AttachmentSyncOperation(() => true, 'file-sql');
        final workSettled = Completer<void>();
        final phase = operation.run(() async {
          try {
            return await sut.service.syncAttachments(allowUploads: false);
          } finally {
            workSettled.complete();
          }
        });
        final verdict = retire
            ? expectLater(
                phase,
                throwsA(same(AttachmentSyncOperation.cancelled)),
              )
            : phase.then((result) => expect(result.downloadedCount, 1));
        try {
          await held.entered.future.timeout(const Duration(seconds: 5));
          if (retire) {
            await operation.stop();
            await verdict;
            expect(workSettled.isCompleted, isFalse);
          }
        } finally {
          held.release.complete();
          await verdict;
          await workSettled.future;
        }
        final rows = await sut.db.select(sut.db.attachments).get();
        if (retire) {
          expect(rows, before);
          expect(held.rollbacks, greaterThan(0));
        } else {
          expect(rows.single.syncId, syncId);
          expect(rows.single.filePath, localPath);
          expect(held.commits, greaterThan(0));
          await operation.stop();
          expect(await sut.db.select(sut.db.attachments).get(), rows);
        }
        expect(held.dispatchedInsideTransaction, isTrue);
        expect(await File(localPath).readAsBytes(), [1, 2, 3, 4]);
      },
    );
  }

  test(
    'Settings attachment opt-out releases uploads after failed write',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedPendingLocalAttachment(sut);
      expect((await sut.service.syncAttachments()).uploadedCount, 1);
      await _seedPendingLocalAttachment(
        sut,
        fileName: 'next.bin',
        parent: await sut.db.select(sut.db.messages).getSingle(),
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      when(
        sut.auth.captureAccountOperationAuthority,
      ).thenAnswer((_) => TestAccountAuthority());
      when(
        () => sut.auth.setAttachmentSyncEnabled(false),
      ).thenAnswer((_) async => throw const FileSystemException());
      final container = ProviderContainer(
        overrides: [
          syncAuthProvider.overrideWithValue(sut.auth),
          syncServiceProvider.overrideWithValue(MockSyncService()),
          attachmentSyncServiceProvider.overrideWithValue(sut.service),
        ],
      );
      addTearDown(container.dispose);
      container.read(attachmentSyncEnabledProvider.notifier).state = true;
      final entered = Completer<void>();
      final release = Completer<void>();
      sut.adapter.beforeSelect = (table) async {
        if (table != 'sync_attachments' || entered.isCompleted) return;
        entered.complete();
        await release.future;
      };
      final disabling = container
          .read(settingsPrivacyControllerProvider.notifier)
          .setAttachmentSyncEnabled(false);
      final failure = expectLater(
        disabling,
        throwsA(isA<FileSystemException>()),
      );
      try {
        await entered.future.timeout(const Duration(seconds: 5));
        await expectLater(
          sut.service.syncAttachments(),
          throwsA(isA<AsyncOperationCancelledException>()),
        );
      } finally {
        release.complete();
        await failure;
      }
      expect(
        lines,
        contains(contains(LogEvents.syncAttachmentDeleteFailed.id)),
      );
      expect(container.read(attachmentSyncEnabledProvider), isTrue);
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
        isEmpty,
      );
      expect((await sut.service.syncAttachments()).uploadedCount, 1);
    },
  );

  test(
    'Settings attachment opt-out and re-enable preserve master order',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedPendingLocalAttachment(sut);
      expect((await sut.service.syncAttachments()).uploadedCount, 1);
      var saved = true;
      final engineValues = <bool>[];
      final engine = MockSyncService();
      when(() => engine.setAttachmentSyncEnabled(any())).thenAnswer((call) {
        engineValues.add(call.positionalArguments.single as bool);
      });
      when(
        sut.auth.captureAccountOperationAuthority,
      ).thenAnswer((_) => TestAccountAuthority());
      when(sut.auth.getAttachmentSyncEnabled).thenAnswer((_) async => saved);
      when(() => sut.auth.setAttachmentSyncEnabled(any())).thenAnswer((
        call,
      ) async {
        saved = call.positionalArguments.single as bool;
      });
      final container = ProviderContainer(
        overrides: [
          syncAuthProvider.overrideWithValue(sut.auth),
          syncServiceProvider.overrideWithValue(engine),
          attachmentSyncServiceProvider.overrideWithValue(sut.service),
        ],
      );
      addTearDown(container.dispose);
      final enabled = container.read(attachmentSyncEnabledProvider.notifier);
      enabled.state = true;
      final controller = container.read(
        settingsPrivacyControllerProvider.notifier,
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      var reads = 0;
      sut.adapter.beforeSelect = (table) async {
        if (table != 'sync_attachments') return;
        if (reads++ != 0) return;
        entered.complete();
        await release.future;
      };
      final disabling = controller.setAttachmentSyncEnabled(false);
      try {
        await entered.future.timeout(const Duration(seconds: 5));
        expect(container.read(settingsPrivacyControllerProvider), isTrue);
        expect(container.read(attachmentSyncEnabledProvider), isTrue);
        expect(saved, isTrue);
        expect(engineValues, isEmpty);
      } finally {
        release.complete();
      }
      final deleted = await disabling;
      expect(deleted.success, isTrue);
      expect(deleted.deletedCount, 1);
      expect(container.read(settingsPrivacyControllerProvider), isFalse);
      expect(container.read(attachmentSyncEnabledProvider), isFalse);
      expect(saved, isFalse);
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
        isEmpty,
      );

      final beforeEnable = reads;
      final enabledAgain = await controller.setAttachmentSyncEnabled(true);
      expect(enabledAgain.success, isTrue);
      expect(enabledAgain.deletedCount, 0);
      expect(reads, beforeEnable);
      expect(container.read(attachmentSyncEnabledProvider), isTrue);
      expect(saved, isTrue);
      expect(engineValues, [false, true]);
    },
  );

  for (final (label, generation, change) in [
    (
      'cold generation zero uploads an attachment without storing generation',
      0,
      _AttachmentPutChange.none,
    ),
    (
      'cold matching salt uploads an attachment without storing generation',
      1,
      _AttachmentPutChange.none,
    ),
    (
      'replaced session cannot publish metadata after attachment PUT',
      0,
      _AttachmentPutChange.session,
    ),
    (
      'replaced session cannot start attachment upload after reset probe',
      0,
      _AttachmentPutChange.resetProbe,
    ),
    (
      'changed stored generation cannot publish metadata after attachment PUT',
      0,
      _AttachmentPutChange.generation,
    ),
    (
      'erased stored generation cannot publish metadata after attachment PUT',
      0,
      _AttachmentPutChange.eraseGeneration,
    ),
  ]) {
    test(label, () async {
      late _AttachmentSessionAdapter adapter;
      final sut = await _buildSut(
        createAdapter: (client) => adapter = _AttachmentSessionAdapter(client),
      );
      addTearDown(() => _tearDownSut(sut));
      const salt = 'matching-test-salt';
      if (generation != 0) {
        final wipe = await sut.client.wipeAllSyncData();
        sut.client.completeEncryptionIdentityInitialization(
          resetNonce: wipe['reset_nonce'] as String,
          resetGeneration: generation,
        );
      }
      await sut.client.writeProfile({
        'sync_version': 0,
        'encryption_salt': salt,
        'is_deleted': false,
      });
      await _seedPendingLocalAttachment(sut);
      final storage = MockSecureStorageService();
      final backing = <String, String>{
        'sync_encryption_salt': salt,
        if (change != _AttachmentPutChange.none) 'sync_reset_generation': '0',
      };
      when(
        () => storage.localDataIdentity,
      ).thenReturn(const LocalDataIdentity.guest());
      when(() => storage.read(any())).thenAnswer(
        (inv) async => backing[inv.positionalArguments.single as String],
      );
      when(() => storage.write(any(), any())).thenAnswer((inv) async {
        backing[inv.positionalArguments[0] as String] =
            inv.positionalArguments[1] as String;
      });
      final original = sut.adapter.auth;
      addTearDown(() async => (original as dynamic).dispose());
      final wrapped = _MockAttachmentAuthClient();
      var session = original.currentSession!;
      when(() => wrapped.currentSession).thenAnswer((_) => session);
      when(() => wrapped.currentUser).thenAnswer((_) => session.user);
      when(
        () => wrapped.onAuthStateChange,
      ).thenAnswer((_) => original.onAuthStateChange);
      adapter.authOverride = wrapped;
      void replaceSession() {
        session = Session(
          accessToken: 'replacement-attachment-session',
          tokenType: 'bearer',
          user: session.user,
        );
      }

      if (change == _AttachmentPutChange.resetProbe) {
        adapter.beforeSelect = (table) async {
          if (table == 'user_sync_profiles') replaceSession();
        };
      }

      final auth = SyncAuthService(
        supabaseClient: sut.adapter,
        secureStorage: storage,
        deviceSessionProbe: () async => true,
        deviceRegistration: () async {},
      );
      addTearDown(auth.dispose);
      final writes = <String>[];
      final service = AttachmentSyncService(
        db: sut.db,
        encryption: sut.encryption,
        auth: auth,
        supabase: sut.adapter,
        blobStore: _TrackingBlobStore(
          sut.primaryBlobStore,
          writes,
          afterPut: () {
            switch (change) {
              case _AttachmentPutChange.none:
              case _AttachmentPutChange.resetProbe:
                break;
              case _AttachmentPutChange.session:
                replaceSession();
              case _AttachmentPutChange.generation:
                backing['sync_reset_generation'] = '1';
              case _AttachmentPutChange.eraseGeneration:
                backing.remove('sync_reset_generation');
            }
          },
        ),
        legacyBlobStore: SupabaseStorageBlobStore(sut.adapter),
      );
      final upload = service.syncAttachments();
      if (change == _AttachmentPutChange.session ||
          change == _AttachmentPutChange.resetProbe) {
        await expectLater(
          upload,
          throwsA(isA<AsyncOperationCancelledException>()),
        );
        expect(
          wrapped.currentSession?.accessToken,
          'replacement-attachment-session',
        );
      } else {
        final result = await upload;
        expect(
          result.uploadedCount,
          change == _AttachmentPutChange.none ? 1 : 0,
          reason: result.error,
        );
      }
      expect(
        writes,
        hasLength(change == _AttachmentPutChange.resetProbe ? 0 : 1),
      );
      verifyNever(() => storage.write('sync_reset_generation', any()));
      final rows = await sut.adapter
          .from('sync_attachments')
          .select('storage_path');
      if (change == _AttachmentPutChange.none) {
        expect(
          rows.single['storage_path'],
          startsWith('user-1/.sync-generation/$generation/'),
        );
        expect(backing['sync_reset_generation'], isNull);
      } else {
        expect(rows, isEmpty);
      }
    });
  }

  _registerHeldCursorDiagnostics(_HeldDiagnosticRoute.fullDegraded);
  _registerHeldCursorDiagnostics(_HeldDiagnosticRoute.realtimeDegraded);
  _registerHeldCursorDiagnostics(_HeldDiagnosticRoute.holdReceipt);
  _registerHeldCursorDiagnostics(_HeldDiagnosticRoute.fullTerminal);
  _registerHeldCursorDiagnostics(_HeldDiagnosticRoute.realtimeTerminal);
  _registerAttachmentCycleRegressions();
  test(
    'download database rejection removes newly published plaintext',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'db-rejected');
      await sut.db.customStatement(
        '''CREATE TEMP TRIGGER reject_attachment
      BEFORE INSERT ON attachments BEGIN SELECT RAISE(FAIL, 'injected_db_rejection'); END''',
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await sut.service.syncAttachments(allowUploads: false);
      expect(result.downloadedCount, 0);
      expect(result.failedCount, 1);
      expect(await sut.db.select(sut.db.attachments).get(), isEmpty);
      expect(sut.attachmentsDir.listSync(), isEmpty);
      expect(
        lines.any(
          (line) =>
              line.contains('event=sync.attachment_download.degraded') &&
              line.contains('stage=db'),
        ),
        isTrue,
      );
    },
  );

  for (final repair in [false, true]) {
    test(
      'parent deleted during download rejects publication; repair=$repair',
      () async {
        late _Sut sut;
        Future<void>? deletion;
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        sut = await _buildSut(
          wrapBlobStore: (store) => _TrackingBlobStore(
            store,
            [],
            afterRead: () async {
              deletion = sut.db.transaction(() async {
                await sut.db.delete(sut.db.attachments).go();
                await sut.db
                    .update(sut.db.messages)
                    .write(const MessagesCompanion(isDeleted: Value(true)));
              });
              await deletion;
            },
          ),
        );
        addTearDown(() => _tearDownSut(sut));
        final message = await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'deletion-race');
        if (repair) {
          await sut.db
              .into(sut.db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: message.id,
                  filePath: p.join(sut.attachmentsDir.path, 'missing'),
                  fileName: 'photo.jpg',
                  type: AttachmentType.image,
                  fileSize: 24,
                  syncId: const Value('deletion-race'),
                ),
              );
        }
        final result = await sut.service.syncAttachments(allowUploads: false);
        await deletion;
        expect(result.downloadedCount, 0);
        expect(await sut.db.select(sut.db.attachments).get(), isEmpty);
        expect(sut.attachmentsDir.listSync(), isEmpty);
        expect(
          lines.any((line) => line.contains('step=download_parent_retired')),
          isTrue,
        );
      },
    );
  }
  test(
    'inventory network cause survives attachment phase to exported cycle',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      const cause = SocketException('Failed host lookup: private-canary');
      sut.adapter.beforeSelect = (table) async {
        if (table == 'sync_attachments') throw cause;
      };
      final capture = SilentErrorLogCapture()..install();
      addTearDown(capture.clear);
      final battery = _DiagnosticBattery();
      when(
        () => battery.lastKnownInfo,
      ).thenReturn(const BatteryInfo(isAvailable: false));
      final progress = _DiagnosticProgress();
      when(() => progress.pendingAttachments).thenReturn(0);
      when(
        () => progress.startAttachmentPhase(allowUploads: false),
      ).thenAnswer((_) async {});
      final orchestrator = AttachmentSyncOrchestrator(
        db: sut.db,
        supabase: sut.adapter,
        auth: sut.auth,
        encryption: sut.encryption,
        batteryService: battery,
        realtime: _DiagnosticRealtime(),
        pull: _DiagnosticPull(),
        attachmentSyncService: sut.service,
      )..setEnabled(true);
      final state = _DiagnosticState();
      when(() => state.currentStatus).thenReturn(
        sync.SyncStatus(
          state: sync.SyncState.syncing,
          reason: sync.SyncStatusReason.syncingAttachments,
        ),
      );
      final hooks = PostSyncHooks(
        db: sut.db,
        supabase: sut.adapter,
        state: state,
        queueManager: SyncQueueManager(sut.db),
        auth: sut.auth,
        healthMonitor: _DiagnosticHealth(),
      );
      Object? reported;
      try {
        final cycle = await orchestrator.runForFullSync(
          pulledItems: 0,
          progress: progress,
          allowWrites: false,
          runId: 'diagnostic',
        );
        cycle.requireSuccessful();
      } catch (error, stack) {
        reported = error;
        final result = hooks.finalizeError(error, stack, runId: 'diagnostic');
        expect(result.success, isFalse);
        expect(result.reason, sync.SyncStatusReason.networkErrorWillRetry);
      }
      expect(reported, isNotNull);
      final receipt = capture.lines.singleWhere(
        (line) => line.contains('event=sync.cycle.failed'),
      );
      expect(receipt, contains('errorCode=network_unavailable'));
      expect(
        reported,
        isA<AttachmentSyncFailure>().having(
          (error) => error.cause,
          'cause',
          same(cause),
        ),
      );
      expect(capture.lines.join(), isNot(contains('private-canary')));
    },
  );

  test(
    'item upload cause survives attachment phase to exported cycle',
    () async {
      final sut = await _buildSut(failFirstBlobPut: true);
      addTearDown(() => _tearDownSut(sut));
      await _seedPendingLocalAttachment(sut);
      final capture = SilentErrorLogCapture()..install();
      addTearDown(capture.clear);
      final battery = _DiagnosticBattery();
      when(
        () => battery.lastKnownInfo,
      ).thenReturn(const BatteryInfo(isAvailable: false));
      final progress = _DiagnosticProgress();
      when(() => progress.pendingAttachments).thenReturn(0);
      when(
        () => progress.startAttachmentPhase(allowUploads: true),
      ).thenAnswer((_) async {});
      final orchestrator = AttachmentSyncOrchestrator(
        db: sut.db,
        supabase: sut.adapter,
        auth: sut.auth,
        encryption: sut.encryption,
        batteryService: battery,
        realtime: _DiagnosticRealtime(),
        pull: _DiagnosticPull(),
        attachmentSyncService: sut.service,
      )..setEnabled(true);
      final state = _DiagnosticState();
      when(() => state.currentStatus).thenReturn(
        sync.SyncStatus(
          state: sync.SyncState.syncing,
          reason: sync.SyncStatusReason.syncingAttachments,
        ),
      );
      final hooks = PostSyncHooks(
        db: sut.db,
        supabase: sut.adapter,
        state: state,
        queueManager: SyncQueueManager(sut.db),
        auth: sut.auth,
        healthMonitor: _DiagnosticHealth(),
      );
      Object? reported;
      try {
        final cycle = await orchestrator.runForFullSync(
          pulledItems: 0,
          progress: progress,
          allowWrites: true,
          runId: 'diagnostic',
        );
        cycle.requireSuccessful();
      } catch (error, stack) {
        reported = error;
        final result = hooks.finalizeError(error, stack, runId: 'diagnostic');
        expect(result.success, isFalse);
        expect(result.reason, sync.SyncStatusReason.fullSyncFailed);
      }
      expect(reported, isNotNull);
      final receipt = capture.lines.singleWhere(
        (line) => line.contains('event=sync.cycle.failed'),
      );
      expect(
        receipt,
        contains('errorCode=remote_blob_network_outcome_unknown'),
      );
      expect(
        reported,
        isA<AttachmentSyncFailure>().having(
          (error) => error.cause,
          'cause',
          isA<RemoteBlobStoreException>(),
        ),
      );
      final cause =
          (reported! as AttachmentSyncFailure).cause
              as RemoteBlobStoreException;
      expect(receipt, contains('sourceFailureRef=${cause.sourceFailureRef}'));
    },
  );

  for (final (name, subtype) in [
    (
      'wrapped offline download degrades the full sync cycle',
      RemoteBlobStoreFailureSubtype.network,
    ),
    (
      'wrapped offline download timeout wins in full sync',
      RemoteBlobStoreFailureSubtype.getTimeout,
    ),
    (
      'wrapped offline download with a blob-only timeout keeps full sync failure',
      RemoteBlobStoreFailureSubtype.getHttp5xx,
    ),
  ]) {
    test(name, () async {
      final wrapperTimeout =
          subtype == RemoteBlobStoreFailureSubtype.getTimeout;
      final blobOnlyTimeout =
          subtype == RemoteBlobStoreFailureSubtype.getHttp5xx;
      final offline = !wrapperTimeout && !blobOnlyTimeout;
      final blob = _offlineDownloadFailure(subtype);
      expect(blob.knownOffline, isTrue);
      expect(blob.timedOut, !offline);
      final sut = await _buildSut(
        wrapBlobStore: (store) => _DownloadGateBlobStore(store)..failure = blob,
      );
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'offline-download');
      final capture = SilentErrorLogCapture()..install();
      addTearDown(capture.clear);
      final battery = _DiagnosticBattery();
      when(
        () => battery.lastKnownInfo,
      ).thenReturn(const BatteryInfo(isAvailable: false));
      final progress = _DiagnosticProgress();
      when(() => progress.pendingAttachments).thenReturn(0);
      when(
        () => progress.startAttachmentPhase(allowUploads: false),
      ).thenAnswer((_) async {});
      final orchestrator = AttachmentSyncOrchestrator(
        db: sut.db,
        supabase: sut.adapter,
        auth: sut.auth,
        encryption: sut.encryption,
        batteryService: battery,
        realtime: _DiagnosticRealtime(),
        pull: _DiagnosticPull(),
        attachmentSyncService: sut.service,
      )..setEnabled(true);
      final state = SyncStateMachine(
        SentryService(analytics: AnalyticsService()),
      );
      addTearDown(state.dispose);
      state.setStatus(
        sync.SyncStatus(
          state: sync.SyncState.syncing,
          reason: sync.SyncStatusReason.syncingAttachments,
        ),
      );
      final hooks = PostSyncHooks(
        db: sut.db,
        supabase: sut.adapter,
        state: state,
        queueManager: SyncQueueManager(sut.db),
        auth: sut.auth,
        healthMonitor: _DiagnosticHealth(),
      );
      const runId = 'mvkm2zje12';
      final cycle = await orchestrator.runForFullSync(
        pulledItems: 0,
        progress: progress,
        allowWrites: false,
        runId: runId,
      );
      Object? error;
      StackTrace? stack;
      try {
        cycle.requireSuccessful();
      } catch (failure, trace) {
        error = failure;
        stack = trace;
      }
      expect(error is AttachmentSyncFailure, !wrapperTimeout);
      final download = error is AttachmentSyncFailure ? error.cause : error;
      expect(download is AttachmentDownloadFailure, isTrue);
      expect(
        identical((download as AttachmentDownloadFailure).cause, blob),
        isTrue,
      );
      expect(download.timedOut, wrapperTimeout);

      final publishedStatus = state.statusStream.first;
      final result = hooks.finalizeError(error!, stack!, runId: runId);
      final status = await publishedStatus;
      final reason = offline
          ? sync.SyncStatusReason.networkErrorWillRetry
          : sync.SyncStatusReason.fullSyncFailed;
      expect(result.success, isFalse);
      expect(result.reason, reason);
      expect(
        status.state,
        offline ? sync.SyncState.offline : sync.SyncState.error,
      );
      expect(status.reason, reason);
      expect(status.diagnosticFailureRef == blob.sourceFailureRef, offline);

      final event = wrapperTimeout
          ? LogEvents.syncCycleTimedOut
          : blobOnlyTimeout
          ? LogEvents.syncCycleFailed
          : LogEvents.syncCycleDegraded;
      final runRef = SyncLog.runRef(runId).token;
      final receipts = capture.lines.where(
        (line) =>
            line.contains('event=${event.id} ') &&
            line.contains('runRef=$runRef '),
      );
      expect(receipts.length, 1);
      final receipt = receipts.single;
      expect(
        receipt.contains(blobOnlyTimeout ? ' ERROR ' : ' WARNING '),
        isTrue,
      );
      expect(
        receipt.contains('sourceFailureRef=${blob.sourceFailureRef} '),
        isTrue,
      );
      if (offline) {
        expect(receipt.contains('syncPhase=${blob.syncPhase} '), isTrue);
        expect(receipt.contains('retryState=on_resume '), isTrue);
      } else {
        expect(receipt.contains('syncPhase=syncing_attachments '), isTrue);
        final retryState = wrapperTimeout ? 'outcome_unknown' : 'caller_policy';
        expect(receipt.contains('retryState=$retryState '), isTrue);
      }
    });
  }

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test',
      version: '1.5.176',
      buildNumber: '561',
      buildSignature: '',
    );
  });
  attachmentSafeNameRegressions();
  attachmentDownloadRegressions();
  _registerRealtimeOfflineDownloads();
  group('account ownership across awaits', () {
    test('remote paging aborts before any cross-account write', () async {
      var currentUserId = 'user-1';
      final writeLog = <String>[];
      final sut = await _buildSut(
        currentUserId: () => currentUserId,
        wrapBlobStore: (store) => _TrackingBlobStore(store, writeLog),
      );
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'page-a', uploadBlob: false);
      await _seedRemoteAttachment(sut, syncId: 'page-b', uploadBlob: false);
      sut.adapter.serverRowCap = 1;
      var attachmentPages = 0;
      sut.adapter.beforeSelect = (table) {
        if (table == 'sync_attachments' && ++attachmentPages == 2) {
          currentUserId = 'user-2';
        }
      };
      sut.adapter.beforeUpsert = (table) => writeLog.add('upsert:$table');
      sut.adapter.beforeUpdate = (table) => writeLog.add('update:$table');
      sut.adapter.beforeRpc = (name) => writeLog.add('rpc:$name');

      await expectLater(
        sut.service.syncAttachments(allowUploads: false),
        throwsA(
          isA<SyncOwnershipException>().having(
            (error) => error.failure,
            'failure',
            SyncOwnershipFailure.identityMismatch,
          ),
        ),
      );
      expect(attachmentPages, greaterThanOrEqualTo(2));
      expect(writeLog, isEmpty);
      expect(await sut.db.select(sut.db.attachments).get(), isEmpty);
    });

    test('orphan retry aborts after blob read without writing', () async {
      var currentUserId = 'user-1';
      final writeLog = <String>[];
      final sut = await _buildSut(
        currentUserId: () => currentUserId,
        wrapBlobStore: (store) => _TrackingBlobStore(
          store,
          writeLog,
          afterRead: () => currentUserId = 'user-2',
        ),
      );
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'orphan-switch');
      sut.adapter.beforeUpsert = (table) => writeLog.add('upsert:$table');
      sut.adapter.beforeUpdate = (table) => writeLog.add('update:$table');
      sut.adapter.beforeRpc = (name) => writeLog.add('rpc:$name');

      await expectLater(
        sut.service.retryOrphanedAttachments(),
        throwsA(
          isA<SyncOwnershipException>().having(
            (error) => error.failure,
            'failure',
            SyncOwnershipFailure.identityMismatch,
          ),
        ),
      );
      expect(writeLog, isEmpty);
      expect(await sut.db.select(sut.db.attachments).get(), isEmpty);
      expect(sut.attachmentsDir.listSync(), isEmpty);
    });

    test('single-account cycle still succeeds', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));

      final result = await sut.service.syncAttachments();

      expect(result.success, isTrue, reason: result.error);
      expect(result.uploadedCount, 0);
      expect(result.downloadedCount, 0);
    });
  });

  group('constructor seam', () {
    late SyncEncryptionService preparedEncryption;
    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      // Key derivation is fixture setup, not part of the upload deadline.
      preparedEncryption = await initTestEncryption();
    });
    test('accepts an injected SupabaseClient (testability hook)', () async {
      final sut = await _buildSut(authenticated: false);
      addTearDown(() => _tearDownSut(sut));
      // The seam was added in commit 275f0f6; this smoke test pins it
      // down so future refactors can't accidentally drop it and re-couple
      // the service to Supabase.instance.client.
      expect(sut.service, isNotNull);
    });

    test(
      'default protected blob store retains a finite injected upload deadline',
      () async {
        final sut = await _buildSut(
          useDefaultBlobStores: true,
          preparedEncryption: preparedEncryption,
          timeouts: _tinySyncTimeouts,
        );
        addTearDown(() => _tearDownSut(sut));
        final functions = _MockBlobFunctions();
        final held = Completer<FunctionResponse>();
        var signAttempts = 0;
        when(() => sut.adapter.functions).thenReturn(functions);
        when(
          () => functions.invoke(
            'sync-blob-storage',
            method: HttpMethod.post,
            body: any(named: 'body'),
          ),
        ).thenAnswer((invocation) {
          final body = invocation.namedArguments[#body] as Map;
          expect(body['action'], 'sign-upload');
          expect(body['resetGeneration'], '0');
          signAttempts++;
          return held.future;
        });
        addTearDown(() {
          if (!held.isCompleted) {
            held.complete(const FunctionResponse(status: 400, data: {}));
          }
        });
        final message = await _seedConversationAndMessage(sut);
        final path = p.join(sut.attachmentsDir.path, 'held-sign.bin');
        await _writeLocalFile(path, [1, 2, 3]);
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: message.id,
                filePath: path,
                fileName: 'held-sign.bin',
                type: AttachmentType.document,
                fileSize: 3,
              ),
            );

        final result = await sut.service.syncAttachments();

        expect(result.success, isFalse);
        expect(signAttempts, 1);
        expect(result.failedCount, 1);
        expect(await sut.service.getPendingAttachmentCount(), 1);
        expect(
          await sut.adapter.from('sync_attachments').select('sync_id'),
          isEmpty,
        );
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );
  });

  group('attachment part-file purge', () {
    test(
      'deletes stale owned part before an unavailable blob-store failure',
      () async {
        final now = DateTime.utc(2026, 7, 31, 12);
        final sut = await _buildSut(blobStoreAvailable: false, now: () => now);
        addTearDown(() => _tearDownSut(sut));
        final stalePart = File(
          p.join(
            sut.attachmentsDir.path,
            '.11111111-1111-4111-8111-111111111111-'
            '22222222-2222-4222-8222-222222222222.part',
          ),
        );
        await stalePart.writeAsBytes([1, 2, 3]);
        await stalePart.setLastModified(
          now.subtract(
            AttachmentPartFileManager.staleThreshold +
                const Duration(seconds: 1),
          ),
        );

        final result = await sut.service.syncAttachments();

        expect(result.success, isFalse);
        expect(result.error, contains('Storage bucket not available'));
        expect(await stalePart.exists(), isFalse);
      },
    );
  });

  group('remote maintenance deadlines', () {
    late SyncEncryptionService preparedEncryption;
    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      // Key derivation is fixture preparation, not part of a remote deadline.
      // Stores and service state remain independent for every test.
      preparedEncryption = await initTestEncryption();
    });
    test(
      'tombstone inventory timeout leaves blob and retry marker intact',
      () async {
        final sut = await _buildSut(
          timeouts: _tinySyncTimeouts,
          preparedEncryption: preparedEncryption,
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        const storagePath = 'user-1/pending/file.bin';
        await sut.primaryBlobStore.putObject(storagePath, Uint8List(3));
        await sut.adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'pending',
          'message_sync_id': 'msg-1',
          'encrypted_metadata': 'ct',
          'nonce': 'n',
          'storage_path': storagePath,
          'file_size': 3,
          'is_deleted': true,
          'revision': 2,
        });
        sut.adapter.beforeSelect = (table) {
          if (table == 'sync_attachments') return _neverCompletes<void>();
        };

        await expectLater(
          sut.service.cleanupOrphanedAttachments(),
          throwsA(isA<BoundedRemoteTimeout>()),
        );

        sut.adapter.beforeSelect = null;
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          contains(storagePath),
        );
        final metadata = await sut.adapter
            .from('sync_attachments')
            .select('storage_path')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'pending')
            .maybeSingle();
        expect(metadata?['storage_path'], storagePath);
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    test(
      'blob-finalization timeout is surfaced after the idempotent delete',
      () async {
        final sut = await _buildSut(
          timeouts: _tinySyncTimeouts,
          preparedEncryption: preparedEncryption,
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        const storagePath = 'user-1/finalize-timeout/file.bin';
        await sut.primaryBlobStore.putObject(storagePath, Uint8List(3));
        await sut.adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'finalize-timeout',
          'message_sync_id': 'msg-1',
          'encrypted_metadata': 'ct',
          'nonce': 'n',
          'storage_path': storagePath,
          'file_size': 3,
          'is_deleted': true,
          'revision': 2,
        });
        sut.adapter.beforeAttachmentBlobFinalization = () =>
            _neverCompletes<void>();

        await expectLater(
          sut.service.cleanupOrphanedAttachments(),
          throwsA(isA<BoundedRemoteTimeout>()),
        );

        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          isEmpty,
        );
        sut.adapter.beforeAttachmentBlobFinalization = null;
        final metadata = await sut.adapter
            .from('sync_attachments')
            .select('storage_path')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'finalize-timeout')
            .maybeSingle();
        expect(metadata?['storage_path'], storagePath);
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    for (final table in const [
      'sync_attachments',
      'sync_messages',
      'sync_conversations',
    ]) {
      test(
        'scheduled orphan $table inventory has a read deadline',
        () async {
          final sut = await _buildSut(
            timeouts: _tinySyncTimeouts,
            preparedEncryption: preparedEncryption,
          );
          addTearDown(() => _tearDownSut(sut));
          sut.adapter.beforeSelect = (selectedTable) {
            if (selectedTable == table) return _neverCompletes<void>();
          };

          await expectLater(
            sut.service.findOrphanedAttachments(),
            throwsA(isA<BoundedRemoteTimeout>()),
          );
        },
        timeout: const Timeout(Duration(seconds: 2)),
      );
    }

    test(
      'unknown orphan tombstone stops before blob drain or later writes',
      () async {
        final sut = await _buildSut(
          timeouts: _tinySyncTimeouts,
          preparedEncryption: preparedEncryption,
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            buildEncryptedRow(syncId: 'msg-dead', parentSyncId: 'conv-1'),
          ],
        );
        for (final id in const ['a-orphan', 'b-orphan']) {
          final storagePath = 'user-1/$id/file.bin';
          await sut.primaryBlobStore.putObject(storagePath, Uint8List(3));
          await sut.adapter.from('sync_attachments').upsert({
            'user_id': 'user-1',
            'sync_id': id,
            'message_sync_id': 'msg-dead',
            'encrypted_metadata': 'ct-$id',
            'nonce': 'n-$id',
            'storage_path': storagePath,
            'file_size': 3,
            'is_deleted': false,
            'revision': 1,
          });
        }
        sut.server.forceLegacyTombstoneWithoutCascade(
          userId: 'user-1',
          type: SyncEntityType.message,
          syncId: 'msg-dead',
        );
        var attachmentWrites = 0;
        sut.adapter.afterUpdate = (table) {
          if (table != 'sync_attachments') return null;
          attachmentWrites++;
          return _neverCompletes<void>();
        };

        await expectLater(
          sut.service.cleanupOrphanedAttachments(),
          throwsA(isA<BoundedRemoteTimeout>()),
        );

        expect(attachmentWrites, 1);
        final first = sut.server.findRow(
          userId: 'user-1',
          type: SyncEntityType.attachment,
          syncId: 'a-orphan',
        );
        final second = sut.server.findRow(
          userId: 'user-1',
          type: SyncEntityType.attachment,
          syncId: 'b-orphan',
        );
        expect(first?.isDeleted, isTrue);
        expect(second?.isDeleted, isFalse);
        for (final id in const ['a-orphan', 'b-orphan']) {
          expect(
            await sut.primaryBlobStore.listObjectKeys(
              prefix: 'user-1/$id/file.bin',
            ),
            contains('user-1/$id/file.bin'),
          );
        }
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    test(
      'retry inventory timeout is surfaced before consuming local work',
      () async {
        final sut = await _buildSut(
          timeouts: _tinySyncTimeouts,
          preparedEncryption: preparedEncryption,
        );
        addTearDown(() => _tearDownSut(sut));
        sut.adapter.beforeSelect = (table) {
          if (table == 'sync_attachments') return _neverCompletes<void>();
        };

        await expectLater(
          sut.service.retryOrphanedAttachments(),
          throwsA(isA<BoundedRemoteTimeout>()),
        );
        expect(await sut.db.select(sut.db.attachments).get(), isEmpty);
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    test(
      'delete, usage, and delete-all inventories each retain a deadline',
      () async {
        for (final operation
            in <Future<Object?> Function(AttachmentSyncService)>[
              (service) async => service.deleteRemoteAttachment('missing'),
              (service) => service.getStorageUsage(),
              (service) => service.deleteAllRemoteAttachments(),
            ]) {
          final sut = await _buildSut(
            timeouts: _tinySyncTimeouts,
            preparedEncryption: preparedEncryption,
          );
          sut.adapter.beforeSelect = (table) {
            if (table == 'sync_attachments') return _neverCompletes<void>();
          };
          await expectLater(
            operation(sut.service),
            throwsA(isA<BoundedRemoteTimeout>()),
          );
          await _tearDownSut(sut);
        }
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    test(
      'timed-out sync-version acknowledgement does not double increment',
      () async {
        final sut = await _buildSut(
          timeouts: _tinySyncTimeouts,
          preparedEncryption: preparedEncryption,
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedPendingLocalAttachment(sut, fileName: 'version.bin');
        final before = sut.server.syncVersion('user-1');
        sut.adapter.afterRpc = (functionName) {
          if (functionName == 'increment_sync_version') {
            return _neverCompletes<void>();
          }
        };

        final result = await sut.service.syncAttachments();

        expect(result.success, isTrue);
        expect(result.uploadedCount, 1);
        // The metadata upsert advances the fake version once, and the explicit
        // notification RPC advances it once. A manual fallback would add a
        // third increment.
        expect(sut.server.syncVersion('user-1'), before + 2);
        expect(
          sut.adapter.requestedTables,
          isNot(contains('user_sync_profiles')),
        );
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    test(
      'sync-version fallback read timeout performs no profile write',
      () async {
        final sut = await _buildSut(
          timeouts: _tinySyncTimeouts,
          preparedEncryption: preparedEncryption,
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedPendingLocalAttachment(sut, fileName: 'fallback-read.bin');
        sut.server.injectFailure(FakeFailure.rpcUnavailable);
        var profileUpdates = 0;
        sut.adapter.beforeSelect = (table) {
          if (table == 'user_sync_profiles') return _neverCompletes<void>();
        };
        sut.adapter.afterUpdate = (table) {
          if (table == 'user_sync_profiles') profileUpdates++;
        };

        final result = await sut.service.syncAttachments();

        expect(result.success, isTrue);
        expect(profileUpdates, 0);
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    test(
      'sync-version fallback write timeout performs no later compensation',
      () async {
        final sut = await _buildSut(
          timeouts: _tinySyncTimeouts,
          preparedEncryption: preparedEncryption,
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedPendingLocalAttachment(sut, fileName: 'fallback-write.bin');
        await sut.client.writeProfile({'id': 'user-1', 'sync_version': 7});
        final before = sut.server.syncVersion('user-1');
        sut.server.injectFailure(FakeFailure.rpcUnavailable);
        var profileUpdateAttempts = 0;
        sut.adapter.beforeUpdate = (table) {
          if (table != 'user_sync_profiles') return null;
          profileUpdateAttempts++;
          return _neverCompletes<void>();
        };

        final result = await sut.service.syncAttachments();

        expect(result.success, isTrue);
        expect(profileUpdateAttempts, 1);
        expect(sut.server.syncVersion('user-1'), before + 1);
        expect((await sut.client.readProfile())?['sync_version'], before + 1);
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );
  });

  group('ciphertext epoch migration', () {
    test(
      'rewrites metadata and blobs before retiring the legacy key',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        final original = Uint8List.fromList(
          List<int>.generate(48, (index) => index),
        );
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-epoch',
          originalBytes: original,
        );
        await _seedRemoteAttachment(sut, syncId: 'att-tombstone');
        await sut.service.deleteRemoteAttachment('att-tombstone');
        final tombstoneRevision = sut.server
            .findRow(
              userId: 'user-1',
              type: SyncEntityType.attachment,
              syncId: 'att-tombstone',
            )!
            .revision;

        final before = (await sut.adapter
            .from('sync_attachments')
            .select('encrypted_metadata,nonce,storage_path,revision,updated_at')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'att-epoch')
            .maybeSingle())!;
        sut.encryption.setArgon2idWritesEnabled(true);
        expect(
          sut.encryption.isCurrentCiphertext(
            EncryptedSyncData(
              encryptedContent: before['encrypted_metadata'] as String,
              nonce: before['nonce'] as String,
            ),
          ),
          isFalse,
        );

        expect(await sut.service.migrateRemoteCiphertextToArgon2id(), 0);
        await sut.encryption.retireLegacyKey();

        final after = (await sut.adapter
            .from('sync_attachments')
            .select('encrypted_metadata,nonce,storage_path,revision,updated_at')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'att-epoch')
            .maybeSingle())!;
        final migratedMetadata = EncryptedSyncData(
          encryptedContent: after['encrypted_metadata'] as String,
          nonce: after['nonce'] as String,
        );
        expect(sut.encryption.isCurrentCiphertext(migratedMetadata), isTrue);
        expect(
          await sut.encryption.decryptAttachmentMetadata(migratedMetadata),
          containsPair('file_name', 'photo.jpg'),
        );
        expect(after['revision'], 1);
        final tombstone = (await sut.adapter
            .from('sync_attachments')
            .select('encrypted_metadata,nonce,storage_path,revision,is_deleted')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'att-tombstone')
            .maybeSingle())!;
        expect(tombstone['is_deleted'], isTrue);
        expect(tombstone['storage_path'], isNull);
        expect(tombstone['revision'], tombstoneRevision);
        expect(
          sut.encryption.isCurrentCiphertext(
            EncryptedSyncData(
              encryptedContent: tombstone['encrypted_metadata'] as String,
              nonce: tombstone['nonce'] as String,
            ),
          ),
          isTrue,
        );

        const oldPath = 'user-1/att-epoch/file.bin';
        final newPath = after['storage_path'] as String;
        expect(newPath, startsWith('user-1/.sync-generation/0/'));
        expect(newPath, endsWith('/att-epoch/v2/file.bin'));
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: oldPath),
          isEmpty,
        );
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: newPath),
          contains(newPath),
        );
        final migratedBlob = await sut.primaryBlobStore.getObject(newPath);
        final plaintext = await sut.encryption.decryptAttachmentData(
          EncryptedSyncData(
            encryptedContent: String.fromCharCodes(migratedBlob.sublist(12)),
            nonce: base64Encode(migratedBlob.sublist(0, 12)),
          ),
        );
        expect(plaintext, original);
      },
    );
    test('rejects a v2 envelope copied into a v3 blob path', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'att-downgrade');

      sut.encryption.setArgon2idWritesEnabled(true);
      expect(await sut.service.migrateRemoteCiphertextToArgon2id(), 0);
      final migrated = await sut.adapter
          .from('sync_attachments')
          .select('storage_path')
          .eq('sync_id', 'att-downgrade')
          .maybeSingle();
      final v2Path = migrated!['storage_path'] as String;
      expect(v2Path, startsWith('user-1/.sync-generation/0/'));
      expect(v2Path, endsWith('/att-downgrade/v2/file.bin'));
      const v3Path = 'user-1/att-downgrade/v3/file.bin';
      final v2Envelope = await sut.primaryBlobStore.getObject(v2Path);
      await sut.primaryBlobStore.putObject(v3Path, v2Envelope);
      await sut.adapter
          .from('sync_attachments')
          .update({'storage_path': v3Path, 'base_revision': 1})
          .eq('user_id', 'user-1')
          .eq('sync_id', 'att-downgrade');

      sut.encryption.setAadWritesEnabled(true);
      await expectLater(
        sut.service.migrateRemoteCiphertextToAad(),
        throwsA(
          isA<Exception>().having(
            (error) => error.toString(),
            'message',
            contains('does not match'),
          ),
        ),
      );
    });
    test('ordinary v3 download rejects a legacy blob path', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'att-legacy-download');

      sut.encryption.setArgon2idWritesEnabled(true);
      expect(await sut.service.migrateRemoteCiphertextToArgon2id(), 0);
      sut.encryption.setAadWritesEnabled(true);

      final result = await sut.service.syncAttachments();
      expect(result.success, isFalse);
      expect(result.degraded, isTrue);
      expect(
        sut.service.downloadQuarantine.single.summary,
        'attachment_ciphertext_policy_unclassified',
      );
      expect(sut.service.downloadQuarantine.single.step, 'decrypt');
    });
    test('later sync sweeps an orphaned legacy blob', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      const legacyPath = 'user-1/orphan/file.bin';
      await sut.primaryBlobStore.putObject(
        legacyPath,
        Uint8List.fromList(const [1, 2, 3]),
      );

      expect(await sut.service.sweepLegacyCiphertextBlobs(), 0);
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: legacyPath),
        isEmpty,
      );
    });
    test('legacy blob sweep paginates every account directory', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      final bytes = Uint8List(1);
      for (var index = 0; index < 501; index++) {
        await sut.primaryBlobStore.putObject(
          'user-1/legacy-$index/file.bin',
          bytes,
        );
      }

      expect(await sut.service.sweepLegacyCiphertextBlobs(), 0);
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
        isEmpty,
      );
    });
  });

  group('auth-required guards', () {
    // Each method's first statement checks isAuthenticated and bails
    // before touching Supabase. These tests pin those guards down so a
    // future refactor can't drop them and leak operations to the
    // network.

    test('syncAttachments returns failure when not authenticated', () async {
      final sut = await _buildSut(authenticated: false);
      addTearDown(() => _tearDownSut(sut));
      final r = await sut.service.syncAttachments();
      expect(r.success, isFalse);
      expect(r.error, contains('Not authenticated'));
      expect(
        sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
        completion(isEmpty),
      );
    });

    test(
      'getPendingAttachmentCount returns 0 when not authenticated',
      () async {
        final sut = await _buildSut(authenticated: false);
        addTearDown(() => _tearDownSut(sut));
        await _seedPendingLocalAttachment(sut);
        final before = sut.adapter.requestedTables.length;
        expect(await sut.service.getPendingAttachmentCount(), 0);
        expect(sut.adapter.requestedTables.length, before);

        // Paired control: the same data counts once signed in.
        when(() => sut.auth.isAuthenticated).thenReturn(true);
        when(() => sut.auth.userId).thenReturn('user-1');
        expect(await sut.service.getPendingAttachmentCount(), 1);
        expect(sut.adapter.requestedTables.length, greaterThan(before));
        expect(
          sut.adapter.requestedTables.sublist(before),
          contains('sync_attachments'),
        );
      },
    );

    test(
      'findOrphanedAttachments returns empty when not authenticated',
      () async {
        final sut = await _buildSut(authenticated: false);
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            buildEncryptedRow(syncId: 'msg-dead', parentSyncId: 'conv-1'),
          ],
        );
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-orphan',
          messageSyncId: 'msg-dead',
          uploadBlob: false,
        );
        sut.server.forceLegacyTombstoneWithoutCascade(
          userId: 'user-1',
          type: SyncEntityType.message,
          syncId: 'msg-dead',
        );
        final before = sut.adapter.requestedTables.length;
        expect(await sut.service.findOrphanedAttachments(), isEmpty);
        expect(sut.adapter.requestedTables.length, before);

        // Paired control: the same orphan is found once signed in.
        when(() => sut.auth.isAuthenticated).thenReturn(true);
        when(() => sut.auth.userId).thenReturn('user-1');
        final orphans = await sut.service.findOrphanedAttachments();
        expect(orphans.length, 1);
        expect(orphans.single.syncId, 'att-orphan');
        expect(sut.adapter.requestedTables.length, greaterThan(before));
        expect(
          sut.adapter.requestedTables.sublist(before),
          contains('sync_attachments'),
        );
      },
    );

    test(
      'cleanupOrphanedAttachments returns failure when not authenticated',
      () async {
        final sut = await _buildSut(authenticated: false);
        addTearDown(() => _tearDownSut(sut));
        final r = await sut.service.cleanupOrphanedAttachments();
        expect(r.success, isFalse);
        expect(r.error, contains('Not authenticated'));
      },
    );

    test(
      'deleteAllRemoteAttachments returns failure when not authenticated',
      () async {
        final sut = await _buildSut(authenticated: false);
        addTearDown(() => _tearDownSut(sut));
        final r = await sut.service.deleteAllRemoteAttachments();
        expect(r.success, isFalse);
        expect(r.error, contains('Not authenticated'));
      },
    );

    test('deleteRemoteAttachment is a no-op when not authenticated', () async {
      final sut = await _buildSut(authenticated: false);
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'whatever', uploadBlob: false);
      final before = sut.adapter.requestedTables.length;
      await sut.service.deleteRemoteAttachment('whatever');
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
        isEmpty,
      );
      expect(sut.adapter.requestedTables.length, before);
      expect(
        sut.server
            .findRow(
              userId: 'user-1',
              type: SyncEntityType.attachment,
              syncId: 'whatever',
            )!
            .isDeleted,
        isFalse,
      );

      // Paired control: the same row is tombstoned once signed in.
      when(() => sut.auth.isAuthenticated).thenReturn(true);
      when(() => sut.auth.userId).thenReturn('user-1');
      await sut.service.deleteRemoteAttachment('whatever');
      expect(
        sut.server
            .findRow(
              userId: 'user-1',
              type: SyncEntityType.attachment,
              syncId: 'whatever',
            )!
            .isDeleted,
        isTrue,
      );
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('sync_attachments'),
      );
    });

    test('getStorageUsage returns 0 when not authenticated', () async {
      final sut = await _buildSut(authenticated: false);
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'att-1', uploadBlob: false);
      final before = sut.adapter.requestedTables.length;
      expect(await sut.service.getStorageUsage(), 0);
      expect(sut.adapter.requestedTables.length, before);

      // Paired control: the same row is counted once signed in.
      when(() => sut.auth.isAuthenticated).thenReturn(true);
      when(() => sut.auth.userId).thenReturn('user-1');
      expect(await sut.service.getStorageUsage(), 1);
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('sync_attachments'),
      );
    });

    test('retryOrphanedAttachments returns 0 when not authenticated', () async {
      final sut = await _buildSut(authenticated: false);
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'att-retry');
      final before = sut.adapter.requestedTables.length;
      expect(await sut.service.retryOrphanedAttachments(), 0);
      expect(sut.adapter.requestedTables.length, before);
      expect(await sut.db.select(sut.db.attachments).get(), isEmpty);

      // Paired control: the same attachment is restored once signed in.
      when(() => sut.auth.isAuthenticated).thenReturn(true);
      when(() => sut.auth.userId).thenReturn('user-1');
      expect(await sut.service.retryOrphanedAttachments(), 1);
      final rows = await sut.db.select(sut.db.attachments).get();
      expect(rows.single.syncId, 'att-retry');
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('sync_attachments'),
      );
    });
  });

  group('syncAttachments encryption guard', () {
    test(
      'returns failure when authenticated but encryption uninitialised',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        final tempRoot = Directory.systemTemp.createTempSync(
          'att_sync_uninit_',
        );
        addTearDown(() {
          if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
        });
        AppDirectories.clearCache();
        PathProviderPlatform.instance = _FakePathProviderPlatform(
          tempRoot.path,
        );

        final db = createTestDatabase();
        addTearDown(() => db.close());
        final server = FakeSyncServer.entitled();
        final client = server.newClient(userId: 'user-1');
        final adapter = FakeSupabaseAdapter(client);
        final auth = MockSyncAuthService();
        when(() => auth.isAuthenticated).thenReturn(true);
        when(() => auth.userId).thenReturn('user-1');
        when(
          () => auth.ensureCurrentResetGeneration(),
        ).thenAnswer((_) async => true);

        final uninit = createTestEncryptionService();
        final svc = AttachmentSyncService(
          db: db,
          encryption: uninit,
          auth: auth,
          supabase: adapter,
          blobStore: adapter.createPresignedS3BlobStore(),
          legacyBlobStore: SupabaseStorageBlobStore(adapter),
        );

        final r = await svc.syncAttachments();
        expect(r.success, isFalse);
        expect(r.error, contains('Not authenticated or encrypted'));
        // The guard fires before any storage call.
        expect(await client.listAttachments(''), isEmpty);
      },
    );
  });

  group('setWiping', () {
    test('flipping the wipe flag is safe to call repeatedly', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedPendingLocalAttachment(sut);
      expect(() => sut.service.setWiping(true), returnsNormally);
      expect(() => sut.service.setWiping(false), returnsNormally);
      expect(() => sut.service.setWiping(true), returnsNormally);

      // The flag ends true: the queued file is blocked and stays queued.
      final blocked = await sut.service.syncAttachments();
      expect(blocked.success, isTrue, reason: blocked.error);
      expect(blocked.uploadedCount, 0);
      expect(
        sut.server.rowCount(userId: 'user-1', type: SyncEntityType.attachment),
        0,
      );
      expect(await sut.service.getPendingAttachmentCount(), 1);

      // Clearing the flag lets the same queued file upload.
      sut.service.setWiping(false);
      final resumed = await sut.service.syncAttachments();
      expect(resumed.success, isTrue, reason: resumed.error);
      expect(resumed.uploadedCount, 1);
      expect(
        sut.server.rowCount(userId: 'user-1', type: SyncEntityType.attachment),
        1,
      );
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
        isNotEmpty,
      );
    });

    test(
      'wipe-in-progress blocks uploads even with pending rows queued',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final msg = await _seedConversationAndMessage(sut);

        // Queue a local attachment with bytes on disk.
        final filePath = p.join(sut.attachmentsDir.path, 'photo.bin');
        await _writeLocalFile(filePath, List<int>.generate(64, (i) => i));
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: msg.id,
                filePath: filePath,
                fileName: 'photo.bin',
                type: AttachmentType.image,
                fileSize: 64,
              ),
            );

        sut.service.setWiping(true);
        final r = await sut.service.syncAttachments();

        expect(r.success, isTrue);
        expect(r.uploadedCount, 0);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
          isEmpty,
        );
        expect(
          sut.server.rowCount(
            userId: 'user-1',
            type: SyncEntityType.attachment,
          ),
          0,
        );
      },
    );
  });

  test(
    'large synced history keeps attachment queries within SQLite limits',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedPendingLocalAttachment(sut);
      await sut.db.customStatement('''WITH RECURSIVE history(n) AS (
      SELECT 1 UNION ALL SELECT n + 1 FROM history WHERE n < 50000
    ) INSERT INTO messages(conversation_id, content, role, status, sync_id)
      SELECT 1, '', 'user', 'sent', 'history-' || n FROM history''');

      final pending = await sut.service.getPendingAttachmentCount();
      final transfer = await sut.service.getPendingAttachmentTransferCount(
        includeUploads: true,
      );
      final result = await sut.service.syncAttachments();
      expect(result.success, isTrue, reason: result.error);
      expect(result.uploadedCount, 1);
      expect(pending, 1);
      expect(transfer, 1);
    },
  );

  group('pending counts', () {
    test(
      'combines local pending uploads and active remote downloads',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final msg = await _seedConversationAndMessage(sut);

        final localPath = p.join(sut.attachmentsDir.path, 'local.bin');
        await _writeLocalFile(localPath, List<int>.filled(8, 1));
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: msg.id,
                filePath: localPath,
                fileName: 'local.bin',
                type: AttachmentType.document,
                fileSize: 8,
              ),
            );
        await _seedRemoteAttachment(sut, syncId: 'att-remote-count');

        expect(await sut.service.getPendingAttachmentCount(), 2);
        expect(
          await sut.service.getPendingAttachmentTransferCount(
            includeUploads: false,
          ),
          1,
        );
      },
    );

    test(
      'counts active remote downloads without a synced local parent',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final message = await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'att-remote-only');
        await (sut.db.delete(
          sut.db.messages,
        )..where((t) => t.id.equals(message.id))).go();

        expect(await sut.service.getPendingAttachmentCount(), 0);
        expect(
          await sut.service.getPendingAttachmentTransferCount(
            includeUploads: true,
          ),
          1,
        );
      },
    );
  });

  group('bucket-check failure path', () {
    test('aborts when the storage probe loses its session', () async {
      final sut = await _buildSut(useDefaultBlobStores: true);
      addTearDown(() => _tearDownSut(sut));
      // The storage probe invalidates the fake session before it returns.
      sut.server.injectFailure(FakeFailure.authExpired);

      await expectLater(
        sut.service.syncAttachments(),
        throwsA(
          isA<SyncOwnershipException>().having(
            (error) => error.failure,
            'failure',
            SyncOwnershipFailure.noAuthenticatedSession,
          ),
        ),
      );
    });
  });

  group('upload — happy paths', () {
    test('v3 domain-separates attachment metadata from blob bytes', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      sut.encryption.setArgon2idWritesEnabled(true);
      sut.encryption.setAadWritesEnabled(true);
      final message = await _seedConversationAndMessage(sut);
      final original = Uint8List.fromList(List<int>.generate(80, (i) => i));
      final filePath = p.join(sut.attachmentsDir.path, 'aad.bin');
      await _writeLocalFile(filePath, original);
      await sut.db
          .into(sut.db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: filePath,
              fileName: 'aad.bin',
              type: AttachmentType.document,
              fileSize: original.length,
            ),
          );

      final result = await sut.service.syncAttachments();

      expect(result.uploadedCount, 1);
      final local = (await sut.db.select(sut.db.attachments).get()).single;
      final remote = (await sut.adapter
          .from('sync_attachments')
          .select('encrypted_metadata,nonce,storage_path,revision')
          .eq('user_id', 'user-1')
          .eq('sync_id', local.syncId!)
          .maybeSingle())!;
      final metadataEnvelope = EncryptedSyncData(
        encryptedContent: remote['encrypted_metadata'] as String,
        nonce: remote['nonce'] as String,
      );
      final metadataContext = SyncCiphertextContext(
        ownerUserId: 'user-1',
        recordType: 'sync_attachments.metadata',
        recordId: local.syncId!,
        revision: 1,
      );
      final blobContext = SyncCiphertextContext(
        ownerUserId: 'user-1',
        recordType: 'sync_attachments.blob',
        recordId: local.syncId!,
        revision: 1,
      );
      expect(
        await sut.encryption.decryptAttachmentMetadata(
          metadataEnvelope,
          context: metadataContext,
        ),
        containsPair('file_name', 'aad.bin'),
      );
      await expectLater(
        sut.encryption.decryptAttachmentMetadata(
          metadataEnvelope,
          context: blobContext,
        ),
        throwsA(isA<SyncEncryptionException>()),
      );

      final blob = await sut.primaryBlobStore.getObject(
        remote['storage_path'] as String,
      );
      final blobEnvelope = EncryptedSyncData(
        encryptedContent: String.fromCharCodes(blob.sublist(12)),
        nonce: base64Encode(blob.sublist(0, 12)),
      );
      expect(
        await sut.encryption.decryptAttachmentData(
          blobEnvelope,
          context: blobContext,
        ),
        original,
      );
      await expectLater(
        sut.encryption.decryptAttachmentData(
          blobEnvelope,
          context: metadataContext,
        ),
        throwsA(isA<SyncEncryptionException>()),
      );
    });

    test(
      'uploads pending attachments, writes metadata + storage object',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final msg = await _seedConversationAndMessage(sut);

        // Two pending attachments without syncId (service generates one).
        final fileA = p.join(sut.attachmentsDir.path, 'a.bin');
        final fileB = p.join(sut.attachmentsDir.path, 'b.bin');
        await _writeLocalFile(fileA, List<int>.generate(16, (i) => i));
        await _writeLocalFile(fileB, List<int>.generate(32, (i) => 255 - i));

        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: msg.id,
                filePath: fileA,
                fileName: 'a.bin',
                type: AttachmentType.image,
                fileSize: 16,
              ),
            );
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: msg.id,
                filePath: fileB,
                fileName: 'b.bin',
                type: AttachmentType.image,
                fileSize: 32,
              ),
            );

        final r = await sut.service.syncAttachments();

        expect(r.success, isTrue);
        expect(r.uploadedCount, 2);
        // Each attachment lands as a fake storage object whose path matches
        // the production layout '<userId>/<syncId>/file.bin'.
        final paths = await sut.primaryBlobStore.listObjectKeys(
          prefix: 'user-1/',
        );
        expect(paths.length, 2);
        for (final path in paths) {
          expect(path, startsWith('user-1/'));
          expect(path, endsWith('/file.bin'));
        }
        // Metadata rows landed in the attachments table.
        expect(
          sut.server.rowCount(
            userId: 'user-1',
            type: SyncEntityType.attachment,
          ),
          2,
        );
        // Local rows learned their new syncIds.
        final updated = await sut.db.select(sut.db.attachments).get();
        expect(updated.every((a) => a.syncId != null), isTrue);
        // Sync version was bumped once after at least one upload.
        expect(sut.server.syncVersion('user-1'), greaterThan(0));
      },
    );

    test('skips already-known attachments (idempotent re-run)', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      final msg = await _seedConversationAndMessage(sut);
      final filePath = p.join(sut.attachmentsDir.path, 'a.bin');
      await _writeLocalFile(filePath, List<int>.generate(8, (i) => i));
      await sut.db
          .into(sut.db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: msg.id,
              filePath: filePath,
              fileName: 'a.bin',
              type: AttachmentType.image,
              fileSize: 8,
            ),
          );

      // First run uploads.
      final first = await sut.service.syncAttachments();
      expect(first.uploadedCount, 1);
      final storageAfterFirst = await sut.primaryBlobStore.listObjectKeys(
        prefix: 'user-1/',
      );
      final syncVersionAfterFirst = sut.server.syncVersion('user-1');

      // Second run is a no-op: knownAttachmentIds contains the syncId.
      final second = await sut.service.syncAttachments();
      expect(second.success, isTrue);
      expect(second.uploadedCount, 0);
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
        storageAfterFirst,
      );
      // No additional sync_version bump (no upload → no _incrementSyncVersion).
      expect(sut.server.syncVersion('user-1'), syncVersionAfterFirst);
    });
  });

  group('unavailable local attachments', () {
    test(
      'missing local-only file does not fail or remain pending forever',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final msg = await _seedConversationAndMessage(sut);

        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: msg.id,
                filePath: p.join(sut.attachmentsDir.path, 'missing.bin'),
                fileName: 'missing.bin',
                type: AttachmentType.document,
                fileSize: 12,
              ),
            );

        var progressCalls = 0;
        expect(await sut.service.getPendingAttachmentCount(), 0);
        final r = await sut.service.syncAttachments(
          onProgress: () => progressCalls++,
        );

        expect(r.success, isTrue, reason: r.error);
        expect(r.uploadedCount, 0);
        expect(r.failedCount, 0);
        expect(progressCalls, 0);
        expect(
          sut.server.rowCount(
            userId: 'user-1',
            type: SyncEntityType.attachment,
          ),
          0,
        );
      },
    );

    test(
      'file over the sync size limit is set aside without failing the phase',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final msg = await _seedConversationAndMessage(sut);
        const oversize = 50 * 1024 * 1024 + 1;
        final filePath = p.join(sut.attachmentsDir.path, 'oversize.bin');
        await _writeLocalFile(filePath, const []);
        // Sparse: the size is what the scan reads, the bytes are never read.
        final handle = await File(filePath).open(mode: FileMode.append);
        await handle.truncate(oversize);
        await handle.close();
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: msg.id,
                filePath: filePath,
                fileName: 'oversize.bin',
                type: AttachmentType.image,
                fileSize: oversize,
              ),
            );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        for (var cycle = 0; cycle < 2; cycle++) {
          lines.clear();
          var progressCalls = 0;
          final r = await sut.service.syncAttachments(
            onProgress: () => progressCalls++,
          );

          expect(r.success, isTrue, reason: r.error);
          expect(r.uploadedCount, 0);
          expect(r.failedCount, 0);
          expect(progressCalls, 0);
          expect(
            lines.where(
              (line) =>
                  line.contains('stage=upload_oversize_local') &&
                  line.contains('status=observed') &&
                  line.contains('completed=1'),
            ),
            hasLength(1),
          );
          expect(lines.join(), isNot(contains('oversize.bin')));
        }
        expect(
          (await sut.db.select(sut.db.attachments).getSingle()).syncId,
          isNull,
        );
        expect(
          sut.server.rowCount(
            userId: 'user-1',
            type: SyncEntityType.attachment,
          ),
          0,
        );
      },
    );
  });

  group('upload failure paths', () {
    for (final failure in <Object>[
      RemoteBlobStoreException.typed(
        'private-canary',
        subtype: RemoteBlobStoreFailureSubtype.signHttp4xx,
        isRetriable: false,
        action: RemoteBlobAction.signUpload,
      ),
      RemoteBlobStoreException.typed(
        'private-canary',
        subtype: RemoteBlobStoreFailureSubtype.putReceiveTimeout,
        isRetriable: true,
        action: RemoteBlobAction.put,
      ),
      BoundedRemoteTimeout(
        eventId: 'sync.push.timed_out',
        budget: const Duration(seconds: 1),
        cause: TimeoutException('private-canary'),
      ),
    ]) {
      test(
        'item upload retains the original cause and stack: $failure',
        () async {
          final stack = StackTrace.fromString('original item upload stack');
          final sut = await _buildSut(
            wrapBlobStore: (store) => _FailFirstPutBlobStore(
              store,
              failure: failure,
              failureStackTrace: stack,
            ),
          );
          addTearDown(() => _tearDownSut(sut));
          await _seedPendingLocalAttachment(sut);
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final result = await sut.service.syncAttachments();
          expect(result.success, isFalse);
          expect(result.failedCount, 1);
          expect(result.cause, same(failure));
          expect(result.causeStackTrace.toString(), contains(stack.toString()));
          expect(
            lines.any(
              (line) =>
                  line.contains('errorCode=') &&
                  (line.contains('step=upload_item') ||
                      line.contains('event=sync.push.timed_out')),
            ),
            isTrue,
          );
          expect(lines.join(), isNot(contains('private-canary')));
        },
      );
    }

    test(
      'mixed upload results still notify and complete the download subphase',
      () async {
        final sut = await _buildSut(failFirstBlobPut: true);
        addTearDown(() => _tearDownSut(sut));
        final message = await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'att-remote-during-partial');

        for (var index = 0; index < 2; index++) {
          final filePath = p.join(
            sut.attachmentsDir.path,
            'partial-upload-$index.bin',
          );
          await _writeLocalFile(filePath, [index, index + 1]);
          await sut.db
              .into(sut.db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: message.id,
                  filePath: filePath,
                  fileName: 'partial-upload-$index.bin',
                  type: AttachmentType.document,
                  fileSize: 2,
                ),
              );
        }

        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await sut.service.syncAttachments();

        expect(result.success, isFalse);
        expect(result.uploadedCount, 1);
        expect(result.downloadedCount, 1);
        expect(result.failedCount, 1);
        expect(result.error, contains('uploads incomplete'));
        expect(result.cause, isA<RemoteBlobStoreException>());
        expect(result.causeStackTrace, isNotNull);
        final failure = AttachmentSyncFailure(
          result.error!,
          cause: result.cause!,
        );
        expect(failure.errorCode, 'remote_blob_network_outcome_unknown');
        final cause = result.cause! as RemoteBlobStoreException;
        expect(
          lines.any(
            (line) =>
                line.contains('step=upload_item') &&
                line.contains(
                  'errorCode=remote_blob_network_outcome_unknown',
                ) &&
                line.contains('sourceFailureRef=${cause.sourceFailureRef}'),
          ),
          isTrue,
        );
        expect(sut.server.syncVersion('user-1'), greaterThan(0));
        expect(
          (await sut.db.select(sut.db.attachments).get())
              .where(
                (attachment) =>
                    attachment.syncId == 'att-remote-during-partial',
              )
              .single,
          isNotNull,
        );
        expect(await sut.service.getPendingAttachmentCount(), 1);

        final retry = await sut.service.syncAttachments();
        expect(retry.success, isTrue, reason: retry.error);
        expect(retry.uploadedCount, 1);
        expect(await sut.service.getPendingAttachmentCount(), 0);
      },
    );

    test(
      'parent tombstone makes a failed blob cleanup durably retriable',
      () async {
        final sut = await _buildSut(failFirstBlobDelete: true);
        addTearDown(() => _tearDownSut(sut));
        final message = await _seedConversationAndMessage(sut);
        final filePath = p.join(sut.attachmentsDir.path, 'race.bin');
        await _writeLocalFile(filePath, List<int>.generate(16, (i) => i));
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: message.id,
                filePath: filePath,
                fileName: 'race.bin',
                type: AttachmentType.document,
                fileSize: 16,
              ),
            );
        var parentDeleted = false;
        sut.adapter.beforeUpsert = (table) async {
          if (table != 'sync_attachments' || parentDeleted) return;
          parentDeleted = true;
          final result = await sut.client.push(
            type: SyncEntityType.message,
            batch: [
              EncryptedRow(
                syncId: 'msg-1',
                encryptedContent: 'deleted',
                nonce: 'deleted',
                parentSyncId: 'conv-1',
                isDeleted: true,
                revision: 2,
                baseRevision: 1,
              ),
            ],
          );
          expect(result.acceptedSyncIds, ['msg-1']);
        };

        final result = await sut.service.syncAttachments();

        expect(result.success, isFalse);
        expect(result.uploadedCount, 0);
        expect(result.failedCount, 1);
        expect(parentDeleted, isTrue);
        final local = (await sut.db.select(sut.db.attachments).get()).single;
        expect(local.syncId, isNotNull);
        final saved = await sut.adapter
            .from('sync_attachments')
            .select('storage_path')
            .eq('sync_id', local.syncId!)
            .maybeSingle();
        final storagePath = saved!['storage_path'] as String;
        expect(storagePath, startsWith('user-1/.sync-generation/0/'));
        expect(storagePath, endsWith('/${local.syncId}/file.bin'));
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          contains(storagePath),
        );
        final remote = sut.server.findRow(
          userId: 'user-1',
          type: SyncEntityType.attachment,
          syncId: local.syncId!,
        );
        expect(remote, isNotNull);
        expect(remote!.isDeleted, isTrue);
        final metadata = await sut.adapter
            .from('sync_attachments')
            .select('storage_path')
            .eq('user_id', 'user-1')
            .eq('sync_id', local.syncId!)
            .maybeSingle();
        expect(metadata?['storage_path'], storagePath);

        final cleanup = await sut.service.cleanupOrphanedAttachments();
        expect(cleanup.success, isTrue, reason: cleanup.error);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          isEmpty,
        );
        final cleanedMetadata = await sut.adapter
            .from('sync_attachments')
            .select('storage_path')
            .eq('user_id', 'user-1')
            .eq('sync_id', local.syncId!)
            .maybeSingle();
        expect(cleanedMetadata?['storage_path'], isNull);
        final retry = await sut.service.syncAttachments();
        expect(retry.success, isTrue, reason: retry.error);
      },
    );
    test('ambiguous metadata acknowledgement never deletes the blob', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      final message = await _seedConversationAndMessage(sut);
      final filePath = p.join(sut.attachmentsDir.path, 'ambiguous.bin');
      await _writeLocalFile(filePath, List<int>.generate(8, (i) => i));
      await sut.db
          .into(sut.db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: filePath,
              fileName: 'ambiguous.bin',
              type: AttachmentType.document,
              fileSize: 8,
            ),
          );
      var failLookup = false;
      sut.adapter.afterUpsert = (table) {
        if (table != 'sync_attachments' || failLookup) return;
        failLookup = true;
        throw StateError('Injected lost metadata acknowledgement');
      };
      sut.adapter.beforeSelect = (table) {
        if (table != 'sync_attachments' || !failLookup) return;
        failLookup = false;
        throw StateError('Injected inconclusive metadata lookup');
      };

      final result = await sut.service.syncAttachments();

      expect(result.success, isFalse);
      expect(result.uploadedCount, 0);
      expect(result.failedCount, 1);
      final local = (await sut.db.select(sut.db.attachments).get()).single;
      expect(local.syncId, isNotNull);
      final saved = await sut.adapter
          .from('sync_attachments')
          .select('storage_path')
          .eq('sync_id', local.syncId!)
          .maybeSingle();
      final storagePath = saved!['storage_path'] as String;
      expect(storagePath, startsWith('user-1/.sync-generation/0/'));
      expect(storagePath, endsWith('/${local.syncId}/file.bin'));
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
        contains(storagePath),
      );
      final remote = sut.server.findRow(
        userId: 'user-1',
        type: SyncEntityType.attachment,
        syncId: local.syncId!,
      );
      expect(remote, isNotNull);
      expect(remote!.isDeleted, isFalse);
      final retry = await sut.service.syncAttachments();
      expect(retry.success, isTrue, reason: retry.error);
      expect(retry.uploadedCount, 0);
    });
  });

  group('download regression', () {
    test(
      'duplicate legacy rows repair after a completed primary download',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final message = await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'att-duplicate');
        for (var index = 0; index < 2; index++) {
          await sut.db
              .into(sut.db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: message.id,
                  filePath: p.join(
                    sut.attachmentsDir.path,
                    'att-duplicate-photo.jpg',
                  ),
                  fileName: 'photo.jpg',
                  type: AttachmentType.image,
                  fileSize: 24,
                ),
              );
        }
        await expectLater(
          (sut.db.select(sut.db.attachments)..where(
                (t) => t.filePath.equals(
                  p.join(sut.attachmentsDir.path, 'att-duplicate-photo.jpg'),
                ),
              ))
              .getSingleOrNull(),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'original query error',
              'Too many elements',
            ),
          ),
        );
        final legacyRows = await sut.db.select(sut.db.attachments).get();
        await sut.db
            .into(sut.db.workspaceFiles)
            .insert(
              WorkspaceFilesCompanion.insert(
                fileUuid: '11111111-1111-4111-8111-111111111111',
                scope: 'home',
                path: 'photo.jpg',
                name: 'photo.jpg',
                kind: 'image',
                sizeBytes: 24,
                storagePath: 'photo.jpg',
                origin: 'attachment',
                attachmentId: Value(legacyRows.last.id),
              ),
            );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await sut.service.syncAttachments(allowUploads: false);
        expect(
          lines.any(
            (line) =>
                line.contains('stage=primary_blob_download') &&
                line.contains('status=completed'),
          ),
          isTrue,
        );
        expect(result.success, isTrue, reason: lines.join('\n'));
        final rows = await sut.db.select(sut.db.attachments).get();
        expect(rows, hasLength(1));
        expect(rows.single.syncId, 'att-duplicate');
        final workspaceFile = await sut.db
            .select(sut.db.workspaceFiles)
            .getSingle();
        expect(workspaceFile.attachmentId, rows.single.id);

        for (final row in rows) {
          expect(
            await File(row.filePath).readAsBytes(),
            List.generate(24, (i) => i),
          );
        }
      },
    );
  });

  group('download — happy path', () {
    test(
      'large local scan finds the same top-level files and stays non-recursive',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-present',
          fileName: 'photo.jpg',
          originalBytes: Uint8List.fromList([1, 2, 3, 4]),
          uploadBlob: false,
        );
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-nested',
          fileName: 'photo.jpg',
          originalBytes: Uint8List.fromList([5, 6, 7, 8]),
        );
        final present = File(
          p.join(sut.attachmentsDir.path, 'att-present-photo.jpg'),
        );
        present.writeAsBytesSync([1, 2, 3, 4]);
        final nested = Directory(p.join(sut.attachmentsDir.path, 'nested'))
          ..createSync();
        File(
          p.join(nested.path, 'att-nested-photo.jpg'),
        ).writeAsBytesSync([5, 6, 7, 8]);
        for (var index = 0; index < 2000; index++) {
          File(
            p.join(sut.attachmentsDir.path, 'filler-$index'),
          ).writeAsBytesSync([index & 255]);
        }

        final result = await sut.service.syncAttachments(allowUploads: false);

        expect(result.success, isTrue, reason: result.error);
        expect(result.downloadedCount, 2);
        final rows = await sut.db.select(sut.db.attachments).get();
        expect(
          rows.singleWhere((row) => row.syncId == 'att-present').filePath,
          present.path,
        );
        final nestedRow = rows.singleWhere((row) => row.syncId == 'att-nested');
        expect(p.dirname(nestedRow.filePath), sut.attachmentsDir.path);
        expect(await File(nestedRow.filePath).readAsBytes(), [5, 6, 7, 8]);
      },
    );

    test(
      'foreground scan leaves retained tombstone cleanup to maintenance',
      () async {
        final sut = await _buildSut(failFirstBlobDelete: true);
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'att-retained-tombstone');

        await expectLater(
          sut.service.deleteRemoteAttachment('att-retained-tombstone'),
          throwsA(isA<RemoteBlobStoreException>()),
        );
        const storagePath = 'user-1/att-retained-tombstone/file.bin';
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          contains(storagePath),
        );

        final sync = await sut.service.syncAttachments();

        expect(sync.success, isTrue, reason: sync.error);
        expect(sync.downloadedCount, 0);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          contains(storagePath),
          reason: 'foreground download must not perform tombstone maintenance',
        );
        final retained = await sut.adapter
            .from('sync_attachments')
            .select('storage_path,is_deleted')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'att-retained-tombstone')
            .maybeSingle();
        expect(retained?['is_deleted'], isTrue);
        expect(retained?['storage_path'], storagePath);

        final cleanup = await sut.service.cleanupOrphanedAttachments();
        expect(cleanup.success, isTrue, reason: cleanup.error);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          isEmpty,
        );
        final cleared = await sut.adapter
            .from('sync_attachments')
            .select('storage_path')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'att-retained-tombstone')
            .maybeSingle();
        expect(cleared?['storage_path'], isNull);
      },
    );

    test('fetches remote attachment whose local file is missing', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);

      // Pre-seed an encrypted file in fake storage with the production
      // layout: nonce bytes (12) prepended to ciphertext bytes.
      final originalBytes = Uint8List.fromList(
        List<int>.generate(48, (i) => i * 3),
      );
      final encryptedFile = await sut.encryption.encryptAttachmentData(
        originalBytes,
      );
      final nonceBytes = base64.decode(encryptedFile.nonce);
      final contentBytes = Uint8List.fromList(
        encryptedFile.encryptedContent.codeUnits,
      );
      final combined = Uint8List(nonceBytes.length + contentBytes.length);
      combined.setRange(0, nonceBytes.length, nonceBytes);
      combined.setRange(nonceBytes.length, combined.length, contentBytes);

      const storagePath = 'user-1/att-remote-1/file.bin';
      await sut.primaryBlobStore.putObject(storagePath, combined);

      // Encrypt metadata too — the service decrypts it during download.
      final encryptedMeta = await sut.encryption.encryptAttachmentMetadata(
        fileName: 'photo.jpg',
        type: 'image',
        fileSize: originalBytes.length,
        mimeType: 'image/jpeg',
      );

      // Lay the metadata row through the adapter so extras are captured.
      await sut.adapter.from('sync_attachments').upsert({
        'user_id': 'user-1',
        'sync_id': 'att-remote-1',
        'message_sync_id': 'msg-1',
        'encrypted_metadata': encryptedMeta.encryptedContent,
        'nonce': encryptedMeta.nonce,
        'storage_path': storagePath,
        'file_size': originalBytes.length,
        'is_deleted': false,
        'revision': 1,
      });

      // No local row yet — the download path should create one.
      expect(await sut.db.select(sut.db.attachments).get(), isEmpty);

      final r = await sut.service.syncAttachments();

      expect(r.success, isTrue);
      expect(r.downloadedCount, 1);
      final rows = await sut.db.select(sut.db.attachments).get();
      expect(rows.length, 1);
      expect(rows.single.syncId, 'att-remote-1');
      expect(rows.single.fileName, 'photo.jpg');
      final on = File(rows.single.filePath);
      expect(await on.exists(), isTrue);
      expect(await on.readAsBytes(), originalBytes);
    });

    test(
      'repairs a synced attachment row whose local file is missing',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final message = await _seedConversationAndMessage(sut);
        final originalBytes = Uint8List.fromList(
          List<int>.generate(48, (i) => 255 - i),
        );
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-stale-local',
          fileName: 'restored.jpg',
          mimeType: 'image/jpeg',
          originalBytes: originalBytes,
        );

        final missingPath = p.join(
          sut.attachmentsDir.path,
          'unavailable-old-photo.jpg',
        );
        final attachmentId = await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: message.id,
                filePath: missingPath,
                fileName: 'old-photo.jpg',
                type: AttachmentType.image,
                fileSize: 999,
                mimeType: const Value('application/octet-stream'),
                syncId: const Value('att-stale-local'),
              ),
            );

        expect(await sut.service.getPendingAttachmentCount(), 1);
        final result = await sut.service.syncAttachments();

        expect(result.success, isTrue, reason: result.error);
        expect(result.downloadedCount, 1);
        expect(await sut.service.getPendingAttachmentCount(), 0);
        final repaired = (await sut.db.select(sut.db.attachments).get()).single;
        expect(repaired.id, attachmentId);
        expect(repaired.syncId, 'att-stale-local');
        expect(repaired.filePath, isNot(missingPath));
        expect(repaired.fileName, 'restored.jpg');
        expect(repaired.fileSize, originalBytes.length);
        expect(repaired.mimeType, 'image/jpeg');
        expect(repaired.thumbnailPath, isNull);
        final restoredFile = File(repaired.filePath);
        expect(await restoredFile.exists(), isTrue);
        expect(await restoredFile.readAsBytes(), originalBytes);
      },
    );

    test(
      '95dgp attachment download recovers a complete message behind the cursor',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        addTearDown(() async => (sut.adapter.auth as dynamic).dispose());
        final userId = sut.auth.userId!;
        const conversationSyncId = 'older-conversation';
        const messageSyncId = 'older-message';
        final conversation = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: conversationSyncId,
          title: 'Earlier conversation',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [conversation],
        );
        final original = buildTestMessage(
          role: MessageRole.assistant,
          thinkingContent: 'Check the source.',
          toolCalls: '[{"id":"call-1","type":"function"}]',
          toolCallId: 'call-1',
          modelId: 'example/model',
          generationId: 'generation-1',
          tokenCount: 12,
          promptTokens: 5,
          completionTokens: 7,
          cost: 0.25,
          webSearchUsed: true,
          searchCost: 0.05,
        );
        final citation = Citation(
          id: 1,
          messageId: original.id,
          url: 'https://example.test',
          title: 'Source',
          snippet: 'Quoted text',
          startIndex: 0,
          endIndex: 6,
          citationIndex: 1,
          createdAt: original.createdAt,
        );
        final encrypted = await sut.encryption.encryptMessage(
          original,
          citations: [citation],
        );
        for (final baseRevision in <int?>[null, 1]) {
          await sut.client.push(
            type: SyncEntityType.message,
            batch: [
              EncryptedRow(
                syncId: messageSyncId,
                parentSyncId: conversationSyncId,
                encryptedContent: encrypted.encryptedContent,
                nonce: encrypted.nonce,
                baseRevision: baseRevision,
              ),
            ],
          );
        }
        final remote = sut.server.findRow(
          userId: userId,
          type: SyncEntityType.message,
          syncId: messageSyncId,
        )!;
        expect(remote.revision, 2);
        await insertTestSyncCursor(
          sut.db,
          entityType: 'message',
          lastSyncAt: remote.serverUpdatedAt.add(const Duration(days: 1)),
        );
        final cursors = CursorManager(sut.db);
        final cursorBefore = await cursors.getCursor('message');
        expect(
          cursorBefore.legacyUpdatedAt!.isAfter(remote.serverUpdatedAt),
          isTrue,
        );
        expect(await sut.db.select(sut.db.messages).get(), isEmpty);
        await _seedRemoteAttachment(
          sut,
          syncId: 'older-message-attachment',
          messageSyncId: messageSyncId,
        );

        final state = SyncStateMachine(
          SentryService(analytics: AnalyticsService()),
        );
        addTearDown(state.dispose);
        final pull = PullPipeline(
          db: sut.db,
          encryption: sut.encryption,
          auth: sut.auth,
          queueManager: SyncQueueManager(sut.db),
          supabase: sut.adapter,
          cursors: cursors,
          state: state,
        );
        final battery = _DiagnosticBattery();
        when(
          () => battery.lastKnownInfo,
        ).thenReturn(const BatteryInfo(isAvailable: false));
        final orchestrator = AttachmentSyncOrchestrator(
          db: sut.db,
          supabase: sut.adapter,
          auth: sut.auth,
          encryption: sut.encryption,
          batteryService: battery,
          realtime: _DiagnosticRealtime(),
          pull: pull,
          attachmentSyncService: sut.service,
        )..setEnabled(true);

        final cycle = await orchestrator.runForRealtime();

        expect(cycle.transfers?.downloadedCount, 1);
        final recovered = await sut.db.select(sut.db.messages).getSingle();
        expect(recovered.syncId == messageSyncId, isTrue);
        final parent = await sut.db.select(sut.db.conversations).getSingle();
        expect(parent.syncId == conversationSyncId, isTrue);
        expect(recovered.conversationId, parent.id);
        for (final (actual, expected, field) in [
          (recovered.content, original.content, 'content'),
          (
            recovered.thinkingContent,
            original.thinkingContent,
            'thinking content',
          ),
          (recovered.toolCalls, original.toolCalls, 'tool calls'),
          (recovered.toolCallId, original.toolCallId, 'tool call ID'),
          (recovered.modelId, original.modelId, 'model ID'),
          (recovered.generationId, original.generationId, 'generation ID'),
          (recovered.tokenCount, original.tokenCount, 'token count'),
          (recovered.promptTokens, original.promptTokens, 'prompt tokens'),
          (
            recovered.completionTokens,
            original.completionTokens,
            'completion tokens',
          ),
          (recovered.cost, original.cost, 'cost'),
          (recovered.webSearchUsed, original.webSearchUsed, 'web search flag'),
          (recovered.searchCost, original.searchCost, 'search cost'),
          (recovered.localRevision, remote.revision, 'server revision'),
        ]) {
          expect(actual == expected, isTrue, reason: 'Recovery lost $field');
        }
        final recoveredCitation = await sut.db
            .select(sut.db.citations)
            .getSingle();
        expect(recoveredCitation.messageId, recovered.id);
        expect(
          (
                recoveredCitation.url,
                recoveredCitation.title,
                recoveredCitation.snippet,
                recoveredCitation.startIndex,
                recoveredCitation.endIndex,
                recoveredCitation.citationIndex,
              ) ==
              (
                citation.url,
                citation.title,
                citation.snippet,
                citation.startIndex,
                citation.endIndex,
                citation.citationIndex,
              ),
          isTrue,
          reason: 'Recovery lost citation metadata',
        );
        final attachment = await sut.db.select(sut.db.attachments).getSingle();
        expect(attachment.messageId, recovered.id);
        expect(await File(attachment.filePath).exists(), isTrue);
        expect(await cursors.getCursor('message'), cursorBefore);
      },
    );

    test(
      'fetches missing parent messages and retries skipped attachments',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));

        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [buildEncryptedRow(syncId: 'conv-late')],
        );
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            buildEncryptedRow(syncId: 'msg-late', parentSyncId: 'conv-late'),
          ],
        );
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-late',
          messageSyncId: 'msg-late',
          fileName: 'late.jpg',
        );

        sut.service.onFetchMissingMessages = (ids) async {
          expect(ids, {'msg-late'});
          final conv = await insertTestConversation(
            sut.db,
            syncId: 'conv-late',
          );
          await insertTestMessage(
            sut.db,
            conversationId: conv.id,
            syncId: 'msg-late',
          );
        };

        final r = await sut.service.syncAttachments();

        expect(r.success, isTrue);
        expect(r.downloadedCount, 1);
        final rows = await sut.db.select(sut.db.attachments).get();
        expect(rows.single.syncId, 'att-late');
        expect(await File(rows.single.filePath).exists(), isTrue);
      },
    );

    test(
      'missing remote blob advances progress and fails the attachment phase',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-missing-blob',
          uploadBlob: false,
        );

        var progressCalls = 0;
        final result = await sut.service.syncAttachments(
          onProgress: () => progressCalls++,
        );

        expect(result.success, isFalse);
        expect(result.downloadedCount, 0);
        expect(result.failedCount, 1);
        expect(result.error, contains('downloads incomplete'));
        expect(progressCalls, 1);
      },
    );

    test(
      'creates a metadata row when the remote file already exists locally',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final msg = await _seedConversationAndMessage(sut);

        final localPath = p.join(sut.attachmentsDir.path, 'att-disk-disk.jpg');
        await _writeLocalFile(localPath, [1, 2, 3, 4]);
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-disk',
          fileName: 'disk.jpg',
          originalBytes: Uint8List.fromList([1, 2, 3, 4]),
          uploadBlob: false,
        );

        final r = await sut.service.syncAttachments();

        expect(r.success, isTrue);
        expect(r.downloadedCount, 1);
        final rows = await sut.db.select(sut.db.attachments).get();
        expect(rows.single.messageId, msg.id);
        expect(rows.single.syncId, 'att-disk');
        expect(p.normalize(rows.single.filePath), p.normalize(localPath));
        expect(rows.single.fileName, 'disk.jpg');
      },
    );

    test(
      're-downloads a truncated prefix-only file instead of adopting it',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        final originalBytes = Uint8List.fromList(
          List<int>.generate(64, (index) => index),
        );
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-truncated',
          fileName: 'restored.bin',
          type: AttachmentType.document,
          mimeType: 'application/octet-stream',
          originalBytes: originalBytes,
        );
        final truncated = File(
          p.join(sut.attachmentsDir.path, 'att-truncated-restored.bin'),
        );
        await truncated.writeAsBytes(originalBytes.take(7).toList());

        final result = await sut.service.syncAttachments();

        expect(result.success, isTrue, reason: result.error);
        expect(result.downloadedCount, 1);
        final attachment =
            (await sut.db.select(sut.db.attachments).get()).single;
        expect(await File(attachment.filePath).readAsBytes(), originalBytes);
        expect(
          sut.attachmentsDir.listSync().whereType<File>().where(
            (file) => file.path.endsWith('.part'),
          ),
          isEmpty,
        );
      },
    );

    test(
      'does not recreate an attachment under a soft-deleted local parent',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final message = await _seedConversationAndMessage(sut);
        await (sut.db.update(sut.db.messages)
              ..where((row) => row.id.equals(message.id)))
            .write(const MessagesCompanion(isDeleted: Value(true)));
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-deleted-parent',
          fileName: 'stale.bin',
          type: AttachmentType.document,
          mimeType: 'application/octet-stream',
          originalBytes: Uint8List.fromList([1, 2, 3, 4]),
        );
        final staleFile = File(
          p.join(sut.attachmentsDir.path, 'att-deleted-parent-stale.bin'),
        );
        await staleFile.writeAsBytes([1, 2, 3, 4]);

        await sut.service.syncAttachments();

        expect(await sut.db.select(sut.db.attachments).get(), isEmpty);
      },
    );

    test(
      'tombstones remote attachments whose cloud parent is deleted',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));

        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [buildEncryptedRow(syncId: 'conv-dead')],
        );
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            buildEncryptedRow(syncId: 'msg-dead', parentSyncId: 'conv-dead'),
          ],
        );
        const storagePath = 'user-1/att-dead/file.bin';
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-dead',
          messageSyncId: 'msg-dead',
          storagePath: storagePath,
        );
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            buildEncryptedRow(
              syncId: 'msg-dead',
              parentSyncId: 'conv-dead',
              isDeleted: true,
              revision: 2,
              baseRevision: 1,
            ),
          ],
        );

        final r = await sut.service.syncAttachments();

        expect(r.success, isTrue);
        expect(r.downloadedCount, 0);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          contains(storagePath),
          reason: 'foreground sync must leave tombstone cleanup to maintenance',
        );
        final row = sut.server.findRow(
          userId: 'user-1',
          type: SyncEntityType.attachment,
          syncId: 'att-dead',
        );
        expect(row!.isDeleted, isTrue);
        final retained = await sut.adapter
            .from('sync_attachments')
            .select('storage_path')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'att-dead')
            .maybeSingle();
        expect(retained?['storage_path'], storagePath);

        final cleanup = await sut.service.cleanupOrphanedAttachments();

        expect(cleanup.success, isTrue, reason: cleanup.error);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          isEmpty,
        );
        final cleaned = await sut.adapter
            .from('sync_attachments')
            .select('storage_path')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'att-dead')
            .maybeSingle();
        expect(cleaned?['storage_path'], isNull);
      },
    );
  });

  group('orphan cleanup', () {
    test(
      'findOrphanedAttachments returns rows whose parent message is gone',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        // Seed conversation + ONE active message + one orphan attachment
        // whose parent message_sync_id does NOT exist on the server.
        await _seedConversationAndMessage(sut);

        // Active attachment under msg-1 (parent exists).
        await sut.adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'att-active',
          'message_sync_id': 'msg-1',
          'encrypted_metadata': 'ct',
          'nonce': 'n',
          'storage_path': 'user-1/att-active/file.bin',
          'file_size': 1,
          'is_deleted': false,
          'revision': 1,
        });
        // Orphan attachment whose parent message doesn't exist on server.
        // FK enforcement requires us to push it under a placeholder parent
        // we then tombstone, so the row exists but has no live parent.
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            buildEncryptedRow(syncId: 'msg-dead', parentSyncId: 'conv-1'),
          ],
        );
        await sut.adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'att-orphan',
          'message_sync_id': 'msg-dead',
          'encrypted_metadata': 'ct',
          'nonce': 'n',
          'storage_path': 'user-1/att-orphan/file.bin',
          'file_size': 1,
          'is_deleted': false,
          'revision': 1,
        });
        // Model a legacy invariant violation from before server-side
        // tombstone cascades were installed.
        sut.server.forceLegacyTombstoneWithoutCascade(
          userId: 'user-1',
          type: SyncEntityType.message,
          syncId: 'msg-dead',
        );

        final orphans = await sut.service.findOrphanedAttachments();
        expect(orphans.length, 1);
        expect(orphans.single.syncId, 'att-orphan');
      },
    );

    test(
      'cleanup preserves attachments whose parent is beyond remote row caps',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);

        final bulkParents = List.generate(
          1000,
          (index) => buildEncryptedRow(
            syncId: 'bulk-${index.toString().padLeft(4, '0')}',
            parentSyncId: 'conv-1',
          ),
        );
        bulkParents.add(
          buildEncryptedRow(syncId: 'msg-zzzz', parentSyncId: 'conv-1'),
        );
        await sut.client.push(type: SyncEntityType.message, batch: bulkParents);

        const protectedPath = 'user-1/att-protected/file.bin';
        await sut.primaryBlobStore.putObject(protectedPath, Uint8List(4));
        await sut.adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'att-protected',
          'message_sync_id': 'msg-zzzz',
          'encrypted_metadata': 'ct',
          'nonce': 'n',
          'storage_path': protectedPath,
          'file_size': 4,
          'is_deleted': false,
          'revision': 1,
        });

        final result = await sut.service.cleanupOrphanedAttachments();

        expect(result.success, isTrue);
        expect(result.foundCount, 0);
        expect(result.cleanedCount, 0);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: protectedPath),
          contains(protectedPath),
        );
        final row = sut.server.findRow(
          userId: 'user-1',
          type: SyncEntityType.attachment,
          syncId: 'att-protected',
        );
        expect(row, isNotNull);
        expect(row!.isDeleted, isFalse);
      },
    );

    test(
      'cleanupOrphanedAttachments tombstones the row and removes storage',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        // Set up the orphan path.
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            buildEncryptedRow(syncId: 'msg-dead', parentSyncId: 'conv-1'),
          ],
        );
        const orphanPath = 'user-1/att-orphan/file.bin';
        await sut.primaryBlobStore.putObject(orphanPath, Uint8List(4));
        await sut.adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'att-orphan',
          'message_sync_id': 'msg-dead',
          'encrypted_metadata': 'ct',
          'nonce': 'n',
          'storage_path': orphanPath,
          'file_size': 4,
          'is_deleted': false,
          'revision': 1,
        });
        sut.server.forceLegacyTombstoneWithoutCascade(
          userId: 'user-1',
          type: SyncEntityType.message,
          syncId: 'msg-dead',
        );

        final r = await sut.service.cleanupOrphanedAttachments();

        expect(r.success, isTrue);
        expect(r.foundCount, 1);
        expect(r.cleanedCount, 1);
        // Storage object removed.
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: orphanPath),
          isEmpty,
        );
        // Sync row tombstoned.
        final row = sut.server.findRow(
          userId: 'user-1',
          type: SyncEntityType.attachment,
          syncId: 'att-orphan',
        );
        expect(row, isNotNull);
        expect(row!.isDeleted, isTrue);
      },
    );
    test(
      'cleanup preserves a concurrently updated attachment and its blob',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            buildEncryptedRow(syncId: 'msg-dead', parentSyncId: 'conv-1'),
          ],
        );
        const storagePath = 'user-1/att-concurrent/file.bin';
        await sut.primaryBlobStore.putObject(storagePath, Uint8List(4));
        await sut.adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'att-concurrent',
          'message_sync_id': 'msg-dead',
          'encrypted_metadata': 'old-ct',
          'nonce': 'old-nonce',
          'storage_path': storagePath,
          'file_size': 4,
          'is_deleted': false,
          'revision': 1,
        });
        sut.server.forceLegacyTombstoneWithoutCascade(
          userId: 'user-1',
          type: SyncEntityType.message,
          syncId: 'msg-dead',
        );
        sut.adapter.beforeUpdate = (table) async {
          if (table != 'sync_attachments') return;
          sut.adapter.beforeUpdate = null;
          await sut.client.push(
            type: SyncEntityType.attachment,
            batch: [
              buildEncryptedRow(
                syncId: 'att-concurrent',
                parentSyncId: 'msg-dead',
                revision: 2,
                baseRevision: 1,
              ),
            ],
          );
        };

        final result = await sut.service.cleanupOrphanedAttachments();

        expect(result.success, isFalse);
        expect(result.foundCount, 1);
        expect(result.cleanedCount, 0);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          contains(storagePath),
        );
        final row = sut.server.findRow(
          userId: 'user-1',
          type: SyncEntityType.attachment,
          syncId: 'att-concurrent',
        );
        expect(row, isNotNull);
        expect(row!.revision, 2);
        expect(row.isDeleted, isFalse);
      },
    );
  });

  group('public read methods', () {
    test(
      'getStorageUsage returns the count of active remote attachments',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);

        for (final id in ['a1', 'a2', 'a3']) {
          await sut.adapter.from('sync_attachments').upsert({
            'user_id': 'user-1',
            'sync_id': id,
            'message_sync_id': 'msg-1',
            'encrypted_metadata': 'ct',
            'nonce': 'n',
            'storage_path': 'user-1/$id/file.bin',
            'file_size': 1,
            'is_deleted': false,
            'revision': 1,
          });
        }

        expect(await sut.service.getStorageUsage(), 3);
      },
    );

    test(
      'getPendingAttachmentCount surfaces local-not-yet-uploaded rows',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final msg = await _seedConversationAndMessage(sut);

        // Two available local attachments with no syncId — both pending.
        for (final name in ['a', 'b']) {
          final filePath = p.join(sut.attachmentsDir.path, '$name.bin');
          await _writeLocalFile(filePath, [1]);
          await sut.db
              .into(sut.db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: msg.id,
                  filePath: filePath,
                  fileName: '$name.bin',
                  type: AttachmentType.image,
                  fileSize: 1,
                ),
              );
        }

        expect(await sut.service.getPendingAttachmentCount(), 2);
      },
    );
  });

  group('delete — remote', () {
    test(
      'deleteRemoteAttachment removes storage + marks metadata deleted',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);

        const storagePath = 'user-1/att-x/file.bin';
        await sut.primaryBlobStore.putObject(storagePath, Uint8List(4));
        await sut.adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'att-x',
          'message_sync_id': 'msg-1',
          'encrypted_metadata': 'ct',
          'nonce': 'n',
          'storage_path': storagePath,
          'file_size': 4,
          'is_deleted': false,
          'revision': 1,
        });

        await sut.service.deleteRemoteAttachment('att-x');

        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
          isEmpty,
        );
        final row = sut.server.findRow(
          userId: 'user-1',
          type: SyncEntityType.attachment,
          syncId: 'att-x',
        );
        expect(row!.isDeleted, isTrue);
      },
    );

    test(
      'deleteRemoteAttachment surfaces deferred blob cleanup failure',
      () async {
        final sut = await _buildSut(failFirstBlobDelete: true);
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        const storagePath = 'user-1/att-failure/file.bin';
        await sut.primaryBlobStore.putObject(storagePath, Uint8List(4));
        await sut.adapter.from('sync_attachments').upsert({
          'user_id': 'user-1',
          'sync_id': 'att-failure',
          'message_sync_id': 'msg-1',
          'encrypted_metadata': 'ct',
          'nonce': 'n',
          'storage_path': storagePath,
          'file_size': 4,
          'is_deleted': false,
          'revision': 1,
        });

        await expectLater(
          sut.service.deleteRemoteAttachment('att-failure'),
          throwsA(isA<RemoteBlobStoreException>()),
        );

        final metadata = await sut.adapter
            .from('sync_attachments')
            .select('storage_path,is_deleted')
            .eq('user_id', 'user-1')
            .eq('sync_id', 'att-failure')
            .maybeSingle();
        expect(metadata?['is_deleted'], isTrue);
        expect(metadata?['storage_path'], storagePath);
      },
    );

    for (final outcome in ['network', 'success', 'timeout']) {
      test('cloud deletion waits for active upload: $outcome', () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        var attempts = 0;
        final sut = await _buildSut(
          timeouts: outcome == 'timeout'
              ? const SyncTimeouts(cycle: Duration(milliseconds: 50))
              : const SyncTimeouts(),
          wrapBlobStore: (store) => _TrackingBlobStore(
            store,
            [],
            beforePut: () async {
              if (++attempts != 1) return;
              entered.complete();
              await release.future;
              if (outcome == 'network') {
                throw RemoteBlobStoreException.typed(
                  'Upload outcome unknown',
                  subtype: RemoteBlobStoreFailureSubtype.network,
                  action: RemoteBlobAction.put,
                  isRetriable: true,
                );
              }
            },
          ),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedPendingLocalAttachment(sut);
        await _seedRemoteAttachment(sut, syncId: 'existing');
        final parent = await sut.db.select(sut.db.messages).getSingle();
        final path = p.join(sut.attachmentsDir.path, 'next.bin');
        await _writeLocalFile(path, [1]);
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: parent.id,
                filePath: path,
                fileName: 'next.bin',
                type: AttachmentType.document,
                fileSize: 1,
              ),
            );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final upload = sut.service.syncAttachments().then<void>(
          (_) {},
          onError: (Object error) =>
              expect(error, isA<AsyncOperationCancelledException>()),
        );
        await entered.future.timeout(const Duration(seconds: 5));
        final deletion = sut.service.deleteAllRemoteAttachments();
        try {
          if (outcome == 'timeout') {
            expect((await deletion).success, isFalse);
            expect(lines, contains(contains('stage=remote_delete_all')));
            expect(
              await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
              hasLength(1),
            );
            return;
          }
        } finally {
          release.complete();
          await upload;
        }
        final result = await deletion;
        expect(result.success, isTrue);
        expect(result.deletedCount, outcome == 'network' ? 1 : 2);
        expect(attempts, 1);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
          isEmpty,
        );
        expect(
          sut.server
              .findRow(
                userId: 'user-1',
                type: SyncEntityType.attachment,
                syncId: 'existing',
              )!
              .isDeleted,
          isTrue,
        );
        expect(
          lines.where(
            (line) =>
                line.contains('stage=upload_item') &&
                line.contains('errorCode=remote_blob_network_outcome_unknown'),
          ),
          hasLength(outcome == 'network' ? 1 : 0),
        );
        expect(lines, isNot(contains(contains('stage=remote_delete_all'))));
      });
    }

    test(
      'deleteAllRemoteAttachments removes every active row + storage object',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);

        for (final id in ['a', 'b']) {
          final sp = 'user-1/$id/file.bin';
          await sut.primaryBlobStore.putObject(sp, Uint8List(2));
          await sut.adapter.from('sync_attachments').upsert({
            'user_id': 'user-1',
            'sync_id': id,
            'message_sync_id': 'msg-1',
            'encrypted_metadata': 'ct',
            'nonce': 'n',
            'storage_path': sp,
            'file_size': 2,
            'is_deleted': false,
            'revision': 1,
          });
        }

        final r = await sut.service.deleteAllRemoteAttachments();

        expect(r.success, isTrue);
        expect(r.deletedCount, 2);
        expect(
          await sut.primaryBlobStore.listObjectKeys(prefix: 'user-1/'),
          isEmpty,
        );
        // Both rows are tombstoned.
        for (final id in ['a', 'b']) {
          final row = sut.server.findRow(
            userId: 'user-1',
            type: SyncEntityType.attachment,
            syncId: id,
          );
          expect(row!.isDeleted, isTrue);
        }
      },
    );

    test(
      'bulk delete preserves the first revision when pagination repeats a row',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        final rows = List.generate(1001, (index) {
          final id = 'bulk-${index.toString().padLeft(4, '0')}';
          return <String, dynamic>{
            'user_id': 'user-1',
            'sync_id': id,
            'message_sync_id': 'msg-1',
            'encrypted_metadata': 'ct-$id',
            'nonce': 'n-$id',
            'storage_path': 'user-1/$id/file.bin',
            'file_size': 1,
            'is_deleted': false,
            'revision': 1,
          };
        });
        await sut.adapter.from('sync_attachments').upsert(rows);
        var attachmentSelects = 0;
        sut.adapter.beforeSelect = (table) async {
          if (table != 'sync_attachments') return;
          attachmentSelects++;
          if (attachmentSelects != 2) return;
          await sut.adapter
              .from('sync_attachments')
              .update({'revision': 2, 'base_revision': 1})
              .eq('user_id', 'user-1')
              .eq('sync_id', 'bulk-0000');
        };

        final result = await sut.service.deleteAllRemoteAttachments();

        expect(result.success, isFalse);
        expect(result.error, contains('1 attachments changed during deletion'));
        final concurrentlyUpdated = sut.server.findRow(
          userId: 'user-1',
          type: SyncEntityType.attachment,
          syncId: 'bulk-0000',
        );
        expect(concurrentlyUpdated!.revision, 2);
        expect(concurrentlyUpdated.isDeleted, isFalse);
      },
    );

    test('tombstone pointer finalization uses bounded RPC batches', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      final rows = List.generate(401, (index) {
        final id = 'finalize-${index.toString().padLeft(3, '0')}';
        return <String, dynamic>{
          'user_id': 'user-1',
          'sync_id': id,
          'message_sync_id': 'msg-1',
          'encrypted_metadata': 'ct-$id',
          'nonce': 'n-$id',
          'storage_path': 'user-1/$id/file.bin',
          'file_size': 1,
          'is_deleted': true,
          'revision': 2,
        };
      });
      await sut.adapter.from('sync_attachments').upsert(rows);

      final result = await sut.service.cleanupOrphanedAttachments();

      expect(result.success, isTrue, reason: result.error);
      expect(sut.adapter.attachmentBlobFinalizationBatchSizes, [200, 200, 1]);
      final retained = await sut.adapter
          .from('sync_attachments')
          .select('storage_path')
          .eq('user_id', 'user-1')
          .eq('is_deleted', true);
      expect(
        (retained as List).where((row) => row['storage_path'] != null),
        isEmpty,
      );
    });

    test(
      'partial tombstone finalization fails and retains changed retry marker',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        for (final id in ['stable', 'changed']) {
          await sut.adapter.from('sync_attachments').upsert({
            'user_id': 'user-1',
            'sync_id': id,
            'message_sync_id': 'msg-1',
            'encrypted_metadata': 'ct-$id',
            'nonce': 'n-$id',
            'storage_path': 'user-1/$id/file.bin',
            'file_size': 1,
            'is_deleted': false,
            'revision': 1,
          });
          await sut.adapter
              .from('sync_attachments')
              .update({'is_deleted': true, 'base_revision': 1})
              .eq('user_id', 'user-1')
              .eq('sync_id', id);
        }
        sut.adapter.beforeAttachmentBlobFinalization = () async {
          sut.adapter.beforeAttachmentBlobFinalization = null;
          await sut.adapter
              .from('sync_attachments')
              .update({'revision': 3, 'base_revision': 2})
              .eq('user_id', 'user-1')
              .eq('sync_id', 'changed');
        };

        final result = await sut.service.cleanupOrphanedAttachments();

        expect(result.success, isFalse);
        expect(result.error, contains('StateError'));
        final rows = await sut.adapter
            .from('sync_attachments')
            .select('sync_id,storage_path,revision')
            .eq('user_id', 'user-1')
            .eq('is_deleted', true);
        final byId = {
          for (final row in rows as List)
            row['sync_id'] as String: row as Map<String, dynamic>,
        };
        expect(byId['stable']?['storage_path'], isNull);
        expect(byId['stable']?['revision'], 2);
        expect(byId['changed']?['storage_path'], isNotNull);
        expect(byId['changed']?['revision'], 3);
      },
    );

    test('deleteAll retries blobs retained on tombstoned metadata', () async {
      final sut = await _buildSut(failFirstBlobDelete: true);
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      const storagePath = 'user-1/retriable/file.bin';
      await sut.primaryBlobStore.putObject(storagePath, Uint8List(3));
      await sut.adapter.from('sync_attachments').upsert({
        'user_id': 'user-1',
        'sync_id': 'retriable',
        'message_sync_id': 'msg-1',
        'encrypted_metadata': 'ct',
        'nonce': 'n',
        'storage_path': storagePath,
        'file_size': 3,
        'is_deleted': false,
        'revision': 1,
      });

      final first = await sut.service.deleteAllRemoteAttachments();

      expect(first.success, isFalse);
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
        isNotEmpty,
      );
      expect(
        sut.server
            .findRow(
              userId: 'user-1',
              type: SyncEntityType.attachment,
              syncId: 'retriable',
            )!
            .isDeleted,
        isTrue,
      );

      final retry = await sut.service.deleteAllRemoteAttachments();

      expect(retry.success, isTrue);
      expect(retry.deletedCount, 0);
      expect(
        await sut.primaryBlobStore.listObjectKeys(prefix: storagePath),
        isEmpty,
      );
      final metadata = await sut.adapter
          .from('sync_attachments')
          .select('storage_path')
          .eq('user_id', 'user-1')
          .eq('sync_id', 'retriable')
          .maybeSingle();
      expect(metadata?['storage_path'], isNull);
    });

    test(
      'deleteAllRemoteAttachments returns deletedCount: 0 on empty set',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final r = await sut.service.deleteAllRemoteAttachments();
        expect(r.success, isTrue);
        expect(r.deletedCount, 0);
      },
    );
  });

  group('retryOrphanedAttachments', () {
    test('downloads attachments whose parent message landed locally after the '
        'original sync', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      // Parent on server + locally.
      await _seedConversationAndMessage(sut);

      // Pre-seed remote attachment whose local row is missing.
      final original = Uint8List.fromList(List<int>.generate(20, (i) => i));
      final enc = await sut.encryption.encryptAttachmentData(original);
      final nonceBytes = base64.decode(enc.nonce);
      final ctBytes = Uint8List.fromList(enc.encryptedContent.codeUnits);
      final combined = Uint8List(nonceBytes.length + ctBytes.length)
        ..setRange(0, nonceBytes.length, nonceBytes)
        ..setRange(
          nonceBytes.length,
          nonceBytes.length + ctBytes.length,
          ctBytes,
        );
      const storagePath = 'user-1/att-retry/file.bin';
      await sut.primaryBlobStore.putObject(storagePath, combined);
      final meta = await sut.encryption.encryptAttachmentMetadata(
        fileName: 'r.jpg',
        type: 'image',
        fileSize: original.length,
        mimeType: 'image/jpeg',
      );
      await sut.adapter.from('sync_attachments').upsert({
        'user_id': 'user-1',
        'sync_id': 'att-retry',
        'message_sync_id': 'msg-1',
        'encrypted_metadata': meta.encryptedContent,
        'nonce': meta.nonce,
        'storage_path': storagePath,
        'file_size': original.length,
        'is_deleted': false,
        'revision': 1,
      });

      final retried = await sut.service.retryOrphanedAttachments();

      expect(retried, 1);
      final rows = await sut.db.select(sut.db.attachments).get();
      expect(rows.single.syncId, 'att-retry');
    });

    test('returns 0 when no remote rows are eligible', () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      expect(await sut.service.retryOrphanedAttachments(), 0);
    });
  });

  group('failure recovery', () {
    test(
      'transient auth failure aborts; refreshSession + retry succeeds',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        final msg = await _seedConversationAndMessage(sut);

        final filePath = p.join(sut.attachmentsDir.path, 'r.bin');
        await _writeLocalFile(filePath, List<int>.generate(8, (i) => i));
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: msg.id,
                filePath: filePath,
                fileName: 'r.bin',
                type: AttachmentType.image,
                fileSize: 8,
              ),
            );

        // First call: inject expiry → bucket check fails.
        sut.server.injectFailure(FakeFailure.authExpired);
        await expectLater(
          sut.service.syncAttachments(),
          throwsA(
            isA<SyncOwnershipException>().having(
              (error) => error.failure,
              'failure',
              SyncOwnershipFailure.noAuthenticatedSession,
            ),
          ),
        );
        // Refresh the fake's session before inspecting storage — the
        // injected expiry sticks until refreshSession clears it, and
        // listAttachments routes through _ensureAuthed.
        await sut.client.refreshSession();
        expect(await sut.client.listAttachments('user-1/'), isEmpty);

        // Re-run; second call must finish the work without re-uploading
        // anything (idempotent recovery).
        final second = await sut.service.syncAttachments();
        expect(second.success, isTrue);
        expect(second.uploadedCount, 1);
        final metadata = await sut.adapter
            .from('sync_attachments')
            .select('storage_path')
            .eq('user_id', 'user-1');
        expect(metadata, hasLength(1));
        final path = metadata.single['storage_path'] as String;
        expect(path, startsWith('user-1/.sync-generation/0/'));
        expect(await sut.primaryBlobStore.listObjectKeys(prefix: path), [path]);
      },
    );
  });
}
