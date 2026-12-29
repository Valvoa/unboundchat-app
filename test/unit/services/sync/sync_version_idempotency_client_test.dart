// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/settings_sync_service.dart';
import 'package:unboundchat/services/sync/supabase_storage_blob_store.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/realtime_subscription.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

const _userId = 'user-1';
const _tinyTimeouts = SyncTimeouts(
  read: Duration(milliseconds: 20),
  write: Duration(milliseconds: 20),
  cycle: Duration(milliseconds: 20),
);

final _uuidV4 = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-'
  r'[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

class _RecordingSupabaseAdapter extends FakeSupabaseAdapter {
  _RecordingSupabaseAdapter(super.client)
    : super(userEmail: 'sync-version@test.invalid');

  final List<Map<String, dynamic>> incrementParams = [];

  @override
  PostgrestFilterBuilder<T> rpc<T>(
    String fn, {
    Map<String, dynamic>? params,
    dynamic get = false,
  }) {
    if (fn == 'increment_sync_version') {
      incrementParams.add(Map<String, dynamic>.from(params ?? const {}));
    }
    return super.rpc<T>(fn, params: params, get: get);
  }
}

class _MockSyncHealthMonitor extends Mock implements SyncHealthMonitor {}

class _MockSyncStateMachine extends Mock implements SyncStateMachine {
  @override
  bool get isWiping => false;
}

class _FakePathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProvider(this.root);

  final String root;

  String _directory(String name) {
    final directory = Directory(path.join(root, name));
    directory.createSync(recursive: true);
    return directory.path;
  }

  @override
  Future<String?> getApplicationSupportPath() async => _directory('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _directory('docs');

  @override
  Future<String?> getApplicationCachePath() async => _directory('cache');

  @override
  Future<String?> getTemporaryPath() async => _directory('tmp');

  @override
  Future<String?> getDownloadsPath() async => _directory('downloads');

  @override
  Future<String?> getLibraryPath() async => _directory('library');

  @override
  Future<String?> getExternalStoragePath() async => _directory('external');

  @override
  Future<List<String>?> getExternalCachePaths() async => [
    _directory('external-cache'),
  ];

  @override
  Future<List<String>?> getExternalStoragePaths({
    StorageDirectory? type,
  }) async => [_directory('external-storage')];
}

SyncIdentityGuard _ownershipGuard() {
  return SyncIdentityGuard(
    identity: LocalDataIdentity.authenticated(_userId),
    currentSupabaseUserId: () => _userId,
  );
}

MockSyncAuthService _authenticatedAuth() {
  final auth = MockSyncAuthService();
  when(() => auth.userId).thenReturn(_userId);
  when(() => auth.isAuthenticated).thenReturn(true);
  when(() => auth.ensureCurrentResetGeneration()).thenAnswer((_) async => true);
  when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
  return auth;
}

List<String> _requestIds(_RecordingSupabaseAdapter adapter) {
  return adapter.incrementParams
      .map((params) => params['p_request_id'] as String)
      .toList();
}

void _expectFreshRequestIds(List<String> ids, int expectedCount) {
  expect(ids, hasLength(expectedCount));
  expect(ids.toSet(), hasLength(expectedCount));
  for (final id in ids) {
    expect(id, matches(_uuidV4));
  }
}

Future<_RecordingSupabaseAdapter> _recordingAdapter() async {
  final server = FakeSyncServer.entitled();
  final client = server.newClient(userId: _userId);
  await client.writeProfile({'id': _userId});
  return _RecordingSupabaseAdapter(client);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('settings sync-version increment', () {
    test('uses a fresh request UUID for every logical attempt', () async {
      final adapter = await _recordingAdapter();
      final service = SettingsSyncService(
        encryption: await initTestEncryption(),
        auth: _authenticatedAuth(),
        supabase: adapter,
        ownershipGuard: _ownershipGuard(),
        timeouts: _tinyTimeouts,
      );

      await service.incrementSyncVersionForSettings();
      await service.incrementSyncVersionForSettings();

      _expectFreshRequestIds(_requestIds(adapter), 2);
      for (final params in adapter.incrementParams) {
        expect(params['p_user_id'], _userId);
      }
    });

    test('timeout defers without fallback or a second RPC', () async {
      final adapter = await _recordingAdapter();
      final service = SettingsSyncService(
        encryption: await initTestEncryption(),
        auth: _authenticatedAuth(),
        supabase: adapter,
        ownershipGuard: _ownershipGuard(),
        timeouts: _tinyTimeouts,
      );
      final neverCompletes = Completer<void>();
      adapter.afterRpc = (functionName) {
        if (functionName == 'increment_sync_version') {
          return neverCompletes.future;
        }
      };

      await service.incrementSyncVersionForSettings();

      _expectFreshRequestIds(_requestIds(adapter), 1);
      expect(adapter.requestedTables, isNot(contains('user_sync_profiles')));
    });
  });

  group('realtime sync-version increment', () {
    RealtimeSubscription buildRealtime(
      _RecordingSupabaseAdapter adapter, {
      Future<void> Function()? onVersionIncrease,
      SyncTimeouts timeouts = _tinyTimeouts,
    }) {
      final auth = _authenticatedAuth();
      when(
        () => auth.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.current);
      return RealtimeSubscription(
        supabase: adapter,
        auth: auth,
        encryption: MockSyncEncryptionService(),
        queueManager: MockSyncQueueManager(),
        healthMonitor: _MockSyncHealthMonitor(),
        state: _MockSyncStateMachine(),
        onVersionIncrease: onVersionIncrease ?? () async {},
        ownershipGuard: _ownershipGuard(),
        timeouts: timeouts,
      );
    }

    test('uses a fresh request UUID for every logical attempt', () async {
      final adapter = await _recordingAdapter();
      final realtime = buildRealtime(adapter);

      await realtime.incrementVersion();
      await realtime.incrementVersion();

      _expectFreshRequestIds(_requestIds(adapter), 2);
      for (final params in adapter.incrementParams) {
        expect(params['p_user_id'], _userId);
      }
    });

    test('timeout defers without fallback or a second RPC', () async {
      final adapter = await _recordingAdapter();
      final realtime = buildRealtime(adapter);
      final neverCompletes = Completer<void>();
      adapter.afterRpc = (functionName) {
        if (functionName == 'increment_sync_version') {
          return neverCompletes.future;
        }
      };

      await realtime.incrementVersion();

      _expectFreshRequestIds(_requestIds(adapter), 1);
      expect(adapter.requestedTables, isNot(contains('user_sync_profiles')));
    });

    group('realtime echoes', () {
      late FakeSyncServer server;
      late FakeSyncServerClient otherDevice;
      late _RecordingSupabaseAdapter adapter;
      late RealtimeSubscription realtime;
      late Completer<void> firstPull;
      late int pulls;

      setUp(() async {
        server = FakeSyncServer.entitled();
        final client = server.newClient(userId: _userId);
        otherDevice = server.newClient(userId: _userId);
        await client.writeProfile({'id': _userId});
        for (var version = 0; version < 10; version++) {
          await client.incrementSyncVersion();
        }
        adapter = _RecordingSupabaseAdapter(client);
        firstPull = Completer<void>();
        pulls = 0;
        realtime = buildRealtime(
          adapter,
          timeouts: const SyncTimeouts(),
          onVersionIncrease: () async {
            pulls++;
            if (pulls == 1) firstPull.complete();
          },
        );
        addTearDown(realtime.unsubscribe);
        expect(await realtime.subscribe(), isTrue);
      });

      test('an early RPC echo preserves the next device update', () async {
        // The fake RPC has committed version 11 and sent its echo. Keep the
        // response pending until that echo has advanced the local baseline.
        adapter.afterRpc = (_) => firstPull.future;

        await realtime.incrementVersion();
        expect(pulls, 1);

        expect(await otherDevice.incrementSyncVersion(), 12);
        await Future<void>.delayed(Duration.zero);
        expect(pulls, 2);
      });

      test('an RPC echo arriving after confirmation starts no pull', () async {
        final releaseEcho = Completer<void>();
        server.profileReadBarrier = releaseEcho.future;
        try {
          await realtime.incrementVersion();
          expect(await adapter.client.currentSyncVersion(), 11);
          expect(pulls, 0);
        } finally {
          releaseEcho.complete();
        }
        await Future<void>.delayed(Duration.zero);
        expect(pulls, 0);

        expect(await otherDevice.incrementSyncVersion(), 12);
        await Future<void>.delayed(Duration.zero);
        expect(pulls, 1);
      });

      test(
        'an early manual write echo preserves the next device update',
        () async {
          server.injectFailure(FakeFailure.rpcUnavailable);
          adapter.afterUpdate = (_) async {
            // The fake profile update does not emit a realtime event.
            adapter.client.emitProfileChangeForTest(syncVersion: 11);
            await firstPull.future;
          };

          await realtime.incrementVersion();
          expect(pulls, 1);

          otherDevice.emitProfileChangeForTest(syncVersion: 12);
          await Future<void>.delayed(Duration.zero);
          expect(pulls, 2);
        },
      );
    });
  });

  group('attachment sync-version increment', () {
    late Directory tempRoot;
    late AppDatabase db;
    late _RecordingSupabaseAdapter adapter;
    late FakeSyncServerClient client;
    late AttachmentSyncService service;
    late Conversation conversation;
    late Directory attachmentsDirectory;

    setUp(() async {
      tempRoot = Directory.systemTemp.createTempSync(
        'sync_version_idempotency_',
      );
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _FakePathProvider(tempRoot.path);

      db = createTestDatabase();
      final server = FakeSyncServer.entitled();
      client = server.newClient(userId: _userId);
      adapter = _RecordingSupabaseAdapter(client);
      final auth = _authenticatedAuth();
      service = AttachmentSyncService(
        db: db,
        encryption: await initTestEncryption(),
        auth: auth,
        supabase: adapter,
        blobStore: adapter.createPresignedS3BlobStore(),
        legacyBlobStore: SupabaseStorageBlobStore(adapter),
        ownershipGuard: _ownershipGuard(),
        timeouts: _tinyTimeouts,
      );
      attachmentsDirectory = await AppDirectories.getAttachmentsDirectory(
        identity: LocalDataIdentity.authenticated(_userId),
      );
      conversation = await insertTestConversation(db, syncId: 'conversation');
      await client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: 'conversation')],
      );
    });

    tearDown(() async {
      await db.close();
      AppDirectories.clearCache();
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    Future<void> seedPendingAttachment(int sequence) async {
      final messageSyncId = 'message-$sequence';
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        syncId: messageSyncId,
      );
      await client.push(
        type: SyncEntityType.message,
        batch: [
          buildEncryptedRow(
            syncId: messageSyncId,
            parentSyncId: 'conversation',
          ),
        ],
      );
      final file = File(
        path.join(attachmentsDirectory.path, 'attachment-$sequence.bin'),
      );
      await file.parent.create(recursive: true);
      await file.writeAsBytes([sequence, 2, 3, 4]);
      await db
          .into(db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: file.path,
              fileName: path.basename(file.path),
              type: AttachmentType.document,
              fileSize: await file.length(),
            ),
          );
    }

    test('uses a fresh request UUID for every logical attempt', () async {
      await seedPendingAttachment(1);
      expect((await service.syncAttachments()).success, isTrue);
      await seedPendingAttachment(2);
      expect((await service.syncAttachments()).success, isTrue);

      _expectFreshRequestIds(_requestIds(adapter), 2);
      for (final params in adapter.incrementParams) {
        expect(params['p_user_id'], _userId);
      }
    });

    test('timeout defers without fallback or a second RPC', () async {
      await seedPendingAttachment(3);
      final neverCompletes = Completer<void>();
      adapter.afterRpc = (functionName) {
        if (functionName == 'increment_sync_version') {
          return neverCompletes.future;
        }
      };

      final result = await service.syncAttachments();

      expect(result.success, isTrue);
      _expectFreshRequestIds(_requestIds(adapter), 1);
      expect(adapter.requestedTables, isNot(contains('user_sync_profiles')));
    });
  });
}
