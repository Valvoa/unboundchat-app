// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' hide SyncState;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_privacy_controller.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/core/utils/app_directories.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_attachment_sync_service.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/service_failure_logs.dart';
import '../../../helpers/settings_account_authority.dart';
import '../../../helpers/sync_fixtures.dart';

part 'sync_off_midway_regressions.dart';

const _owner = 'queue-fixture-owner';
const _skills = 11;
const _filesPerSkill = 10;

/// Rows that may still go up once a group has started.
const _group = 20;
const _backlog = _skills + _skills * _filesPerSkill;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  _registerSyncOffMidwayRegressions();

  for (final (mode, run) in [
    ('full sync', (_Device d) => d.service.sync()),
    ('quick push', (_Device d) => d.service.pushOnly()),
  ]) {
    test('$mode: a chat written behind 121 records leaves at once', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      d.onRequest = (_, _) async {
        if (d.skillRequests != 5 || d.writtenAt != null) return;
        d.writtenAt = d.requests;
        await d.writeChat('Written while the queue is long');
      };

      final result = await run(d);

      expect(result.success, isTrue, reason: result.error);
      final arrived = d.firstWrite('sync_messages')! - d.writtenAt!;
      final announced =
          d.announcements.firstWhere((at) => at > d.writtenAt!) - d.writtenAt!;
      for (final latency in [
        const Duration(milliseconds: 100),
        const Duration(seconds: 3),
      ]) {
        // ignore: avoid_print
        print(
          'MEASURE $mode at ${latency.inMilliseconds} ms: '
          'skill requests ${d.skillRequests}, '
          'chat arrives after ${latency * arrived}, '
          'other devices hear of it after ${latency * announced}, '
          'whole cycle ${latency * d.requests}',
        );
      }
      expect(await d.pendingSkillRows(), 0);
      expect(arrived, lessThanOrEqualTo(8));
      expect(announced, lessThanOrEqualTo(10));
      expect(d.skillRequests, lessThanOrEqualTo(30));
    });

    test('$mode: a waiting chat goes before every skill', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      await d.writeChat('Was waiting already');

      final result = await run(d);

      expect(result.success, isTrue, reason: result.error);
      expect(
        d.firstWrite('sync_messages'),
        lessThan(d.firstWrite('sync_agent_skills')!),
      );
      expect(await d.pendingSkillRows(), 0);
    });

    test('$mode: parents still go before children', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      d.onRequest = (_, _) async {
        if (d.skillRequests != 5 || d.writtenAt != null) return;
        d.writtenAt = d.requests;
        await d.writeChat('In a new project', inNewProject: true);
      };

      final result = await run(d);

      expect(result.success, isTrue, reason: result.error);
      final project = d.firstWrite('sync_folders')!;
      final conversation = d.firstWrite('sync_conversations')!;
      expect(project, lessThan(conversation));
      expect(conversation, lessThan(d.firstWrite('sync_messages')!));
      expect(
        d.firstWrite('sync_agent_skills'),
        lessThan(d.firstWrite('sync_agent_skill_files')!),
      );
      expect((await d.db.select(d.db.syncQueue).get()), isEmpty);
      expect(
        (await d.db.select(d.db.projects).getSingle()).pendingSync,
        isFalse,
      );
    });
  }

  for (final (mode, run) in [
    ('full sync', (_Device d) => d.service.sync()),
    ('quick push', (_Device d) => d.service.pushOnly()),
  ]) {
    test('$mode: changes made during the last group leave at once', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      final old = await d.writeChat('Deleted at the end');
      String? deleted;
      d.adapter.afterUpsert = (_) async {
        if (deleted != null || d.writesPerSkillRow.length < _backlog) return;
        deleted = await d.deleteChat(old);
        await d.writeChat('Written at the end');
      };

      final result = await run(d);

      expect(result.success, isTrue, reason: result.error);
      expect(deleted, isNotNull);
      expect(
        d.stored(SyncEntityType.conversation, deleted!)!.isDeleted,
        isTrue,
      );
      expect(await d.db.select(d.db.syncQueue).get(), isEmpty);
      expect(d.announcements.last, greaterThan(d.lastChatWrite));
    });

    test('$mode: other devices are told twice, not per group', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      await d.writeChat('Was waiting already');

      await run(d);

      expect(d.announcements, hasLength(2));
    });

    test('$mode: sync going off during the notice stops skills', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      await d.writeChat('Was waiting already');
      d.onRequest = (_, name) {
        if (name == 'increment_sync_version') d.syncOn = false;
      };

      await run(d);

      expect(d.writesPerSkillRow, isEmpty);
      expect(await d.pendingSkillRows(), _backlog);
      expect(d.announcements, hasLength(1));
    });
  }

  test('notices during a slow pull start exactly one more pull', () async {
    final (:sender, :receiver, :release) = await _slowReceiver();

    await sender.writeChat('Second');
    await sender.service.pushOnly();
    await sender.writeChat('Third');
    await sender.service.pushOnly();
    await pumpEventQueue();
    expect(receiver.pulls, 1);
    release();
    await receiver.settle();

    expect(receiver.pulls, 2);
    expect(await receiver.chatTitles(), {'First', 'Second', 'Third'});
  });

  for (final (name, stop) in [
    (
      'switching sync off',
      (_Device d) async {
        d.syncOn = false;
        await d.service.unsubscribeFromRealtime();
        d.syncOn = true;
      },
    ),
    (
      'sign-out',
      (_Device d) async {
        d.userId = null;
        await d.service.unsubscribeFromRealtime();
        d.userId = _owner;
      },
    ),
    (
      'an account change',
      (_Device d) async {
        unawaited(d.service.beginLocalDataPartitionSwitch());
        await pumpEventQueue();
        d.service.setWiping(false);
      },
    ),
  ]) {
    test('$name forgets a notice that came during a pull', () async {
      final (:sender, :receiver, :release) = await _slowReceiver();

      await sender.writeChat('Second');
      await sender.service.pushOnly();
      await pumpEventQueue();
      await stop(receiver);
      release();
      await receiver.settle();

      expect(receiver.pulls, 1);
    });
  }

  for (final off in [true, false]) {
    test('a remembered pull with sync ${off ? 'off' : 'on'} midway '
        '${off ? 'skips' : 'runs'} attachments', () async {
      final sender = await _Device.create();
      addTearDown(sender.close);
      final attachments = MockAttachmentSyncService();
      var transfers = 0;
      when(
        () => attachments.syncAttachments(
          onProgress: any(named: 'onProgress'),
          allowUploads: any(named: 'allowUploads'),
          runId: any(named: 'runId'),
        ),
      ).thenAnswer((_) async {
        transfers++;
        return AttachmentSyncResult.success();
      });
      final receiver = await _Device.create(
        server: sender.server,
        attachments: attachments,
      );
      addTearDown(receiver.close);
      receiver.service.setAttachmentSyncEnabled(true);
      await receiver.subscribe();
      await sender.writeChat('From elsewhere');
      await receiver.writeChat('Own');
      var noticed = false;
      receiver.onRequest = (operation, table) async {
        if (table != 'sync_conversations') return;
        if (operation == 'upsert' && !noticed) {
          noticed = true;
          await sender.service.pushOnly();
          await pumpEventQueue();
        } else if (operation == 'select' && receiver.pulls == 1 && off) {
          receiver.syncOn = false;
        }
      };

      await receiver.service.pushOnly();
      await receiver.settle();

      expect(receiver.pulls, 1);
      expect(await receiver.chatTitles(), {'From elsewhere', 'Own'});
      expect(transfers, off ? 0 : 1);
    });
  }

  test('a chat deleted while the skills go up ends up deleted', () async {
    final d = await _Device.create();
    addTearDown(d.close);
    await d.seedSkills();
    final id = await d.writeChat('Deleted soon');
    String? syncId;
    d.onRequest = (_, _) async {
      if (d.skillRequests != 5 || syncId != null) return;
      syncId = await d.deleteChat(id);
    };

    final result = await d.service.sync();

    expect(result.success, isTrue, reason: result.error);
    expect(syncId, isNotNull);
    expect(d.stored(SyncEntityType.conversation, syncId!)!.isDeleted, isTrue);
  });

  test('sign-out stops the cycle and a restart sends each row once', () async {
    final d = await _Device.create();
    addTearDown(d.close);
    await d.seedSkills();
    var writesAfterSignOut = 0;
    d.onRequest = (operation, _) {
      if (d.userId == null && operation == 'upsert') writesAfterSignOut++;
      if (d.skillRequests == 8) d.userId = null;
    };

    await d.service.sync();

    final stoppedAt = d.requests;
    expect(d.userId, isNull);
    expect(writesAfterSignOut, 0);
    expect(await d.pendingSkillRows(), greaterThan(0));
    await pumpEventQueue();
    expect(d.requests, stoppedAt);

    d
      ..userId = _owner
      ..onRequest = null;
    final result = await d.service.sync();

    expect(result.success, isTrue, reason: result.error);
    expect(await d.pendingSkillRows(), 0);
    expect(d.writesPerSkillRow, hasLength(_backlog));
    expect(d.writesPerSkillRow.values, everyElement(1));
  });

  for (final (mode, run) in [
    ('full sync', (_Device d) => d.service.sync()),
    ('quick push', (_Device d) => d.service.pushOnly()),
  ]) {
    test('$mode: turning sync off stops the queue', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      int? writesWhenOff;
      d.onRequest = (_, _) async {
        if (d.skillRequests != 12 || writesWhenOff != null) return;
        writesWhenOff = d.writesPerSkillRow.length;
        d.syncOn = false;
        await d.writeChat('Written after sync went off');
      };

      await run(d);

      // The group under way may finish; no other one starts, nor a chat.
      expect(writesWhenOff, isNotNull);
      expect(
        d.writesPerSkillRow.length - writesWhenOff!,
        lessThanOrEqualTo(_group),
      );
      expect(d.firstWrite('sync_messages'), isNull);
      expect(await d.pendingSkillRows(), greaterThan(0));

      d.syncOn = true;
      d.onRequest = null;
      final result = await d.service.sync();
      expect(result.success, isTrue, reason: result.error);
      expect(await d.pendingSkillRows(), 0);
      expect(d.firstWrite('sync_messages'), isNotNull);
    });

    test('$mode: another account signing in stops the queue', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      int? writesBefore;
      d.onRequest = (_, _) {
        if (d.skillRequests != 12 || writesBefore != null) return;
        writesBefore = d.writesPerSkillRow.length;
        d.userId = 'another-fixture-owner';
      };

      await run(d);

      expect(writesBefore, isNotNull);
      expect(d.writesPerSkillRow, hasLength(writesBefore!));
      expect(await d.pendingSkillRows(), greaterThan(0));
    });
  }

  test('nothing goes up while the account waits for confirmation', () async {
    final d = await _Device.create(confirmationRequired: true);
    addTearDown(d.close);
    await d.seedSkills();

    await d.service.sync();
    await d.service.pushOnly();

    expect(d.writesPerSkillRow, isEmpty);
    expect(await d.pendingSkillRows(), _backlog);
  });

  test('one refused row does not hold back the others', () async {
    final d = await _Device.create();
    addTearDown(d.close);
    await d.seedSkills();
    final refused = _fileId(3, 4);
    d.refuse = refused;
    final logs = captureServiceFailureLogs();

    await d.service.sync();

    expect(logs, contains(_batchEvent('refused')));

    expect(await d.pendingSkillRows(), 1);
    expect(d.stored(SyncEntityType.agentSkillFile, refused), isNull);

    d.refuse = null;
    await d.service.sync();
    expect(await d.pendingSkillRows(), 0);
  });

  for (final (name, error) in [
    ('a dropped connection', const SocketException('fixture drop')),
    ('a gateway timeout', const PostgrestException(message: '', code: '504')),
  ]) {
    test('$name after the write marks nothing as sent', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      var landed = false;
      d.adapter.afterUpsert = (table) {
        if (landed || table != 'sync_agent_skills') return;
        landed = true;
        throw error;
      };
      final logs = captureServiceFailureLogs();

      await d.service.sync();

      expect(logs, contains(_batchEvent('unknown')));

      // The skills are up, but nobody said so; their files wait with them.
      expect(landed, isTrue);
      expect(d.writesPerSkillRow, hasLength(_skills));
      expect(await d.pendingSkillRows(), _backlog);

      final result = await d.service.sync();
      expect(result.success, isTrue, reason: result.error);
      expect(await d.pendingSkillRows(), 0);
      expect(d.writesPerSkillRow, hasLength(_backlog));
      expect(d.writesPerSkillRow.values, everyElement(1));
    });
  }

  test('a group stays within its size once encrypted', () async {
    final d = await _Device.create();
    addTearDown(d.close);
    // 12 KB of text is padded to 16 KB and takes about 22 KB as base64.
    await d.seedSkills(count: 7, files: 0, body: 'x' * 12000);

    final result = await d.service.sync();

    expect(result.success, isTrue, reason: result.error);
    expect(await d.pendingSkillRows(), 0);
    expect(d.skillBatches, [5, 2]);
    expect(d.largestSkillWrite, lessThanOrEqualTo(128 * 1024));
  });

  for (final (name, error, onRead) in [
    ('drops every group', const SocketException('fixture drop'), false),
    ('times out on every group', _timeout, false),
    ('times out on every group read', _timeout, true),
  ]) {
    test('a line that $name still sends each row', () async {
      final d = await _Device.create();
      addTearDown(d.close);
      await d.seedSkills();
      if (onRead) {
        d.adapter.onSelectQuery = (table, _, ids, _) {
          if (table.startsWith('sync_agent_skill') && (ids?.length ?? 0) > 1) {
            throw error;
          }
        };
      } else {
        d.failGroups = error;
      }

      // One group per cycle is found out, then its rows go one by one.
      for (var cycle = 0; cycle < 8; cycle++) {
        await d.service.sync();
      }

      expect(await d.pendingSkillRows(), 0);
      expect(d.writesPerSkillRow, hasLength(_backlog));
      expect(d.writesPerSkillRow.values, everyElement(1));
    });
  }

  test('a write after the check is never overwritten', () async {
    final d = await _Device.create();
    addTearDown(d.close);
    await d.seedSkills();
    final other = await _Device.create(server: d.server);
    addTearDown(other.close);
    await other.seedSkills(
      count: 1,
      files: 0,
      body: 'Newer text',
      at: DateTime.utc(2026, 12, 2),
    );
    var raced = false;
    d.onRequest = (operation, table) async {
      if (raced || operation != 'upsert' || table != 'sync_agent_skills') {
        return;
      }
      raced = true;
      await other.service.pushOnly();
    };

    await d.service.sync();

    expect(raced, isTrue);
    expect(d.stored(SyncEntityType.agentSkill, _skillId(0))!.revision, 1);
    await d.service.sync();

    final skill = await (d.db.select(
      d.db.agentSkills,
    )..where((row) => row.syncId.equals(_skillId(0)))).getSingle();
    expect(skill.body, 'Newer text');
    expect(d.stored(SyncEntityType.agentSkill, _skillId(0))!.revision, 1);
    expect(await d.pendingSkillRows(), 0);
  });
}

/// Two devices, where [receiver] hangs in the pull that the first notice began.
Future<({_Device sender, _Device receiver, void Function() release})>
_slowReceiver() async {
  final sender = await _Device.create();
  addTearDown(sender.close);
  final receiver = await _Device.create(server: sender.server);
  addTearDown(receiver.close);
  await receiver.subscribe();
  final gate = Completer<void>();
  receiver.onRequest = (_, table) async {
    if (table == 'sync_conversations' && !gate.isCompleted) await gate.future;
  };
  await sender.writeChat('First');
  await sender.service.pushOnly();
  await pumpEventQueue();
  expect(receiver.service.isSyncing, isTrue);
  return (sender: sender, receiver: receiver, release: gate.complete);
}

final _timeout = BoundedRemoteTimeout(
  eventId: 'sync.push.timed_out',
  budget: const Duration(seconds: 20),
  cause: TimeoutException('fixture timeout'),
);

Matcher _batchEvent(String outcome) => allOf(
  contains('event=sync.push_batch.degraded '),
  contains('reason=runtime_v2_batch_$outcome'),
);

String _skillId(int skill) =>
    '70000000-0000-4000-8000-${skill.toString().padLeft(12, '0')}';

String _fileId(int skill, int file) =>
    '80000000-0000-4000-8000-${(skill * 100 + file).toString().padLeft(12, '0')}';

/// One installation against the fake server, where every request is counted:
/// they run one at a time, so the count times the latency is the wait.
/// Tells when a cycle counts the files it could not read, its last local step.
final class _RepairCount extends QueryInterceptor {
  void Function()? onRead;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.toLowerCase().startsWith('select count') &&
        args.contains('repairRequired')) {
      onRead?.call();
    }
    return executor.runSelect(statement, args);
  }
}

final class _Device {
  _Device._(
    this.server,
    this.encryption,
    this._confirmationRequired,
    this._attachments,
    this._realFiles,
  ) {
    when(() => _consent.read('sync_enabled')).thenAnswer((_) async {
      await onConsentRead?.call();
      return syncOn?.toString();
    });
    when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
    when(() => auth.userId).thenAnswer((_) => userId);
    when(() => auth.isAuthenticated).thenAnswer((_) => userId != null);
    when(
      () => auth.getCloudAccountState(),
    ).thenAnswer((_) async => SyncCloudAccountState.current);
    when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
    when(
      () => auth.ensureCurrentResetGeneration(),
    ).thenAnswer((_) async => true);
    when(() => auth.bootstrapCiphertextSession()).thenAnswer((_) async => true);
    when(
      () => auth.isArgon2idSyncWriteEnabled(),
    ).thenAnswer((_) async => false);
    when(
      () => auth.beginArgon2idSyncCiphertextMigration(),
    ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
    when(
      () => auth.beginAadSyncCiphertextMigration(),
    ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
    when(() => auth.resetFailedDecryptionAttempts()).thenAnswer((_) async {});
    adapter
      ..beforeDataRequest = _count
      ..beforeRpc = (function) async {
        await _count('rpc', function);
        if (function == 'increment_sync_version') announcements.add(requests);
        if (function == 'get_sync_change_horizon') pulls++;
      }
      ..afterUpdate = (table) {
        if (table == 'user_sync_profiles') profileMarks++;
      }
      ..onUpsertPayload = _noteWrite;
  }

  static Future<_Device> create({
    FakeSyncServer? server,
    bool confirmationRequired = false,
    AttachmentSyncService? attachments,
    bool realFiles = false,
  }) async => _Device._(
    server ?? FakeSyncServer.entitled(),
    await initTestEncryption(),
    confirmationRequired,
    attachments,
    realFiles,
  );

  /// A chat that is already up, with two files that are not.
  static Future<_Device> withTwoFiles() async {
    final root = Directory.systemTemp.createTempSync('sync_off_test_');
    addTearDown(() => root.deleteSync(recursive: true));
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _TempPaths(root.path);
    final d = await create(realFiles: true);
    addTearDown(d.close);
    await d.writeChat('With files');
    expect((await d.service.sync()).success, isTrue);
    final message = await d.db.select(d.db.messages).getSingle();
    for (final name in ['one.bin', 'two.bin']) {
      final file = File('${root.path}/$name')..writeAsBytesSync([1, 2, 3, 4]);
      await d.db
          .into(d.db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: file.path,
              fileName: name,
              type: AttachmentType.document,
              fileSize: 4,
            ),
          );
    }
    d.service.setAttachmentSyncEnabled(true);
    return d;
  }

  final bool _confirmationRequired;
  final AttachmentSyncService? _attachments;
  final bool _realFiles;
  final _consent = MockSecureStorageService();

  /// The stored switch, or null when the person never touched it.
  bool? syncOn = true;
  FutureOr<void> Function()? onConsentRead;

  final FakeSyncServer server;
  final SyncEncryptionService encryption;
  final auth = MockSyncAuthService();
  final repairCount = _RepairCount();
  late final db = AppDatabase.forTesting(
    NativeDatabase.memory().interceptWith(repairCount),
    localDataIdentity: LocalDataIdentity.authenticated(_owner),
  );
  late final adapter = FakeSupabaseAdapter(server.newClient(userId: _owner));
  late final queue = SyncQueueManager(db);
  late final _guard = SyncIdentityGuard(
    identity: db.localDataIdentity,
    currentSupabaseUserId: () => userId,
    syncConfirmationRequired: _confirmationRequired,
  );
  late final blobs = adapter.createPresignedS3BlobStore();
  late final files = AttachmentSyncService(
    db: db,
    encryption: encryption,
    auth: auth,
    supabase: adapter,
    blobStore: blobs,
    legacyBlobStore: blobs,
    ownershipGuard: _guard,
    timeouts: const SyncTimeouts(cycle: Duration(milliseconds: 300)),
  );
  WorkspaceStoragePaths? workspace;
  late final service = SyncService(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queue,
    healthMonitor: SyncHealthMonitor(),
    batteryService: BatteryService(),
    sentry: SentryService(analytics: AnalyticsService()),
    supabase: adapter,
    ownershipGuard: _guard,
    consentStorage: _consent,
    attachmentSyncService: _realFiles ? files : _attachments,
    syncWriteAccess: () => EntitlementDecision.granted,
    runtimeV2Sync: RuntimeV2SyncService(
      db: db,
      encryption: encryption,
      supabase: adapter,
      ownershipGuard: _guard,
      cursors: CursorManager(db),
      storedResetGeneration: () async => 0,
      blobStore: blobs,
      workspaceStorage: workspace,
    ),
  );

  String? userId = _owner;
  int requests = 0;
  int skillRequests = 0;
  int? writtenAt;
  int pulls = 0;
  int lastChatWrite = 0;
  int largestSkillWrite = 0;
  String? refuse;
  Object? failGroups;
  FutureOr<void> Function(String operation, String table)? onRequest;
  void Function()? onChatWrite;
  final chatWrites = <String>[];
  int uploads = 0;
  int profileMarks = 0;
  final announcements = <int>[];
  final writesPerSkillRow = <String, int>{};
  final skillBatches = <int>[];
  final _firstWrites = <String, int>{};

  int? firstWrite(String table) => _firstWrites[table];

  Future<void> _count(String operation, String table) async {
    requests++;
    if (table == 'sign-upload') uploads++;
    // Includes the few reads the pull makes on the same tables.
    if (table.startsWith('sync_agent_skill')) skillRequests++;
    await onRequest?.call(operation, table);
  }

  Future<void> _noteWrite(String table, List<Map<String, dynamic>> rows) async {
    if (rows.any((row) => row['sync_id'] == refuse)) {
      throw const PostgrestException(message: 'fixture refusal', code: '22000');
    }
    _firstWrites.putIfAbsent(table, () => requests);
    if (table == 'sync_messages') lastChatWrite = requests;
    if (table == 'sync_conversations' || table == 'sync_messages') {
      chatWrites.add(table);
      onChatWrite?.call();
    }
    if (!table.startsWith('sync_agent_skill')) return;
    if (failGroups case final error? when rows.length > 1) throw error;
    final size = jsonEncode(rows).length;
    if (size > largestSkillWrite) largestSkillWrite = size;
    skillBatches.add(rows.length);
    for (final row in rows) {
      writesPerSkillRow.update(
        row['sync_id'] as String,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
    }
  }

  StoredRow? stored(SyncEntityType type, String syncId) =>
      server.findRow(userId: _owner, type: type, syncId: syncId);

  Future<void> seedSkills({
    int count = _skills,
    int files = _filesPerSkill,
    String body = 'Body',
    DateTime? at,
  }) async {
    final written = Value(at ?? DateTime.utc(2026, 12));
    for (var skill = 0; skill < count; skill++) {
      final id = await db
          .into(db.agentSkills)
          .insert(
            AgentSkillsCompanion.insert(
              name: 'skill-$skill',
              description: 'Fixture skill',
              frontmatterJson: '{"name":"skill-$skill"}',
              body: body,
              provenance: 'user',
              contentHash: 'a' * 64,
              createdBy: 'user',
              updatedBy: 'user',
              syncId: Value(_skillId(skill)),
              pendingSync: const Value(true),
              localRevision: const Value(1),
              createdAt: written,
              updatedAt: written,
            ),
          );
      for (var file = 0; file < files; file++) {
        final content = 'Reference $file of skill $skill';
        await db
            .into(db.agentSkillFiles)
            .insert(
              AgentSkillFilesCompanion.insert(
                skillId: id,
                path: 'references/$file.md',
                kind: 'references',
                content: content,
                sizeBytes: utf8.encode(content).length,
                contentHash: sha256.convert(utf8.encode(content)).toString(),
                syncId: Value(_fileId(skill, file)),
                pendingSync: const Value(true),
                localRevision: const Value(1),
                createdAt: written,
                updatedAt: written,
              ),
            );
      }
    }
  }

  Future<int> pendingSkillRows() async {
    final skills = await (db.select(
      db.agentSkills,
    )..where((row) => row.pendingSync.equals(true))).get();
    final files = await (db.select(
      db.agentSkillFiles,
    )..where((row) => row.pendingSync.equals(true))).get();
    return skills.length + files.length;
  }

  Future<Set<String>> chatTitles() async => {
    for (final chat in await db.select(db.conversations).get()) chat.title,
  };

  Future<void> subscribe() async {
    await server.newClient(userId: _owner).writeProfile({
      'encryption_salt': 'fixture-salt',
    });
    expect(await service.subscribeToRealtimeUpdates(), isTrue);
  }

  /// Waits for the running sync and any that follows it.
  Future<void> settle() async {
    await pumpEventQueue();
    while (service.isSyncing) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await pumpEventQueue();
    }
  }

  Future<int> writeChat(String title, {bool inNewProject = false}) async {
    final project = inNewProject
        ? await db
              .into(db.projects)
              .insert(
                ProjectsCompanion.insert(
                  name: 'New project',
                  pendingSync: const Value(true),
                ),
              )
        : null;
    final chat = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: title,
            projectId: Value(project),
            pendingSync: const Value(true),
          ),
        );
    final message = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: chat,
            content: 'First message',
            role: MessageRole.user,
            status: MessageStatus.sent,
            pendingSync: const Value(true),
          ),
        );
    await queue.enqueueConversation(
      conversationId: chat,
      operation: SyncOperation.create,
    );
    await queue.enqueueMessage(
      messageId: message,
      operation: SyncOperation.create,
    );
    return chat;
  }

  /// Deletes [chat] the way the app queues it and returns its sync ID.
  Future<String?> deleteChat(int chat) async {
    final row = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(chat))).getSingle();
    final plan = await queue.prepareDeleteForEntity(
      entityType: 'conversation',
      entityId: chat,
      localSyncId: row.syncId,
    );
    await (db.update(db.conversations)..where((t) => t.id.equals(chat))).write(
      ConversationsCompanion(
        isDeleted: const Value(true),
        pendingSync: const Value(true),
        localRevision: Value(row.localRevision + 1),
      ),
    );
    await queue.enqueueConversation(
      conversationId: chat,
      syncId: plan.syncId,
      operation: SyncOperation.delete,
    );
    return plan.syncId;
  }

  Future<void> close() async {
    service.dispose();
    await db.close();
  }
}
