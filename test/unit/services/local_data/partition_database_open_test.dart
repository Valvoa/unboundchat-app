// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/restore_open_guard.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/trace/drift_agent_trace_reader.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/memory_identity_persistence.dart';
import '../../../helpers/mock_backup_scheduler.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/recording_browser_profile_engine.dart';
import '../../../helpers/recording_partition_hooks.dart';
import '../../../helpers/reminder_tasks_repository.dart';
import '../../../helpers/service_failure_logs.dart';

const _guest = LocalDataIdentity.guest();
final _account = LocalDataIdentity.authenticated('synthetic-owner');

final class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;

  /// Holds whoever asks where the databases are, until completed.
  Completer<void>? held;

  @override
  Future<String?> getApplicationSupportPath() async {
    await held?.future;
    return root;
  }

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
}

final class _KeyStore extends TestFlutterSecureStoragePlatform {
  _KeyStore([Map<String, String>? saved]) : super({...?saved});
  bool failDatabaseKey = false;

  /// Never answers a read of this owner's database key.
  LocalDataIdentity? silent;

  int restoreJournalReads = 0;
  Future<void> Function()? secondJournalRead;

  /// Never answers the next read of the journal; [silenced] tells when it came.
  bool silentJournal = false;
  Completer<void> silenced = Completer<void>();

  /// While set, the first read of the journal waits until the second began.
  Completer<void>? secondJournalReadBegan;

  /// Holds the next database open at its key read, until released.
  Completer<void>? _held;
  Completer<void> _reached = Completer<void>();

  Future<void> holdNextOpen() {
    _held = Completer<void>();
    _reached = Completer<void>();
    return _reached.future;
  }

  void release({bool failing = false}) {
    final held = _held;
    _held = null;
    if (failing) {
      held?.completeError(StateError('synthetic key store interruption'));
    } else {
      held?.complete();
    }
  }

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    if (key.contains('pending_backup_restore')) {
      if (silentJournal) {
        silentJournal = false;
        silenced.complete();
        return Completer<String>().future;
      }
      final turn = ++restoreJournalReads;
      if (turn == 1) await secondJournalReadBegan?.future;
      if (turn == 2) {
        secondJournalReadBegan?.complete();
        secondJournalReadBegan = null;
        await secondJournalRead?.call();
      }
    }
    if (key.contains('database_encryption_key')) {
      if (silent case final owner? when key.contains(owner.namespace!)) {
        return Completer<String>().future;
      }
      if (failDatabaseKey) throw StateError('synthetic key store failure');
      final held = _held;
      if (held != null && !_reached.isCompleted) {
        _reached.complete();
        await held.future;
      }
    }
    return super.read(key: key, options: options);
  }
}

const _insertTrace =
    'INSERT INTO agent_trace_records (run_id, seq, at, elapsed_ms, kind, '
    "json, bytes) VALUES ('run', 1, 1, 1, 'run', '{}', 2)";

/// The production store of the saved owner, which can also refuse.
final class _IdentityStore extends MemoryIdentityPersistence {
  final _saved = SecureStorageLocalDataIdentityPersistence();
  bool fail = false;

  @override
  Future<LocalDataIdentity> read() async => value = await _saved.read();

  @override
  Future<void> write(LocalDataIdentity identity) async {
    if (fail) throw StateError('synthetic identity store failure');
    await _saved.write(identity);
    await super.write(identity);
  }
}

/// The production hooks, held before the rebuild that replaces the database.
final class _HeldHooks extends RecordingPartitionHooks {
  _HeldHooks(super.ref, this.beforeRebuild)
    : super(delegate: RiverpodLocalDataPartitionHooks(ref));
  final Future<void> Function() beforeRebuild;
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {
    await beforeRebuild();
    await super.invalidateAndRebuild(identity);
  }
}

/// The production controller, hooks and [databaseProvider] over encrypted
/// files on disk. A sign-out that opened Guest twice failed with "database is
/// locked", and Try again failed until the app was restarted.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _KeyStore keys;
  late _IdentityStore identities;
  late ProviderContainer container;
  late List<String> logs;
  late MockBackupService backup;
  late MockBackupScheduler scheduler;
  late Directory root;
  late ProviderContainer Function() start;
  Future<void> Function()? beforeRebuild;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStoragePlatform.instance = keys = _KeyStore();
    root = await Directory.systemTemp.createTemp('partition-open-');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    AppDirectories.clearCache();
    logs = captureServiceFailureLogs();
    beforeRebuild = null;
    backup = MockBackupService();
    when(backup.recoverPendingRestore).thenAnswer((_) async {});
    when(backup.protectCommittedMediaRestore).thenAnswer((_) async {});
    scheduler = MockBackupScheduler();
    when(scheduler.rebindActiveIdentity).thenAnswer((_) async {});
    when(scheduler.unbindActiveIdentity).thenAnswer((_) async {});
    identities = _IdentityStore()..value = _guest;
    final sync = MockSyncService();
    when(sync.beginLocalDataPartitionSwitch).thenAnswer((_) async {});
    when(sync.dispose).thenReturn(null);
    start = () => ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(identities),
        localDataPartitionHooksProvider.overrideWith(
          (ref) => _HeldHooks(ref, () async => beforeRebuild?.call()),
        ),
        secureStorageProvider.overrideWith(
          (ref) => SecureStorageService(
            localDataIdentity: ref.watch(localDataIdentityProvider),
          ),
        ),
        syncServiceProvider.overrideWithValue(sync),
        tasksRepositoryProvider.overrideWithValue(ReminderTasksRepository()),
        taskReminderServiceProvider.overrideWithValue(
          AgentReminderService(
            channelName: () => 'test',
            channelDescription: () => 'test',
            platform: TargetPlatform.linux,
          ),
        ),
        backupServiceProvider.overrideWithValue(backup),
        settingsBackupSchedulerProvider.overrideWithValue(scheduler),
      ],
    );
    container = start();
    addTearDown(() async {
      // A failed test may still hold an open, and closing waits for it.
      keys.release();
      if (container.exists(databaseProvider)) {
        await container.read(databaseProvider).close().catchError((_) {});
      }
      container.dispose();
      AppDirectories.clearCache();
      PathProviderPlatform.instance = paths;
      await root.delete(recursive: true);
    });
  });

  AppDatabase database() => container.read(databaseProvider);
  Future<bool> become(LocalDataIdentity identity) =>
      activateAuthLocalDataIdentity(
        container.read,
        identity.userId,
        isCurrent: () => true,
      );
  Future<bool> tryAgain() async {
    await container
        .read(localDataPartitionControllerProvider.notifier)
        .retryFailedOperation();
    return container.read(localDataPartitionControllerProvider).isReady;
  }

  /// Begins to leave the account, is cancelled while closing, and stays.
  Future<void> cancelLeaving() async {
    var current = true;
    database().addBeforeCloseHook(() async => current = false);
    final left = await activateAuthLocalDataIdentity(
      container.read,
      null,
      isCurrent: () => current,
    );
    expect(left, isFalse);
    expect(identities.value, _account);
    expect(await become(_account), isTrue, reason: logs.join('\n'));
  }

  Future<int> shown() async =>
      (await DriftAgentTraceReader(database()).forRun('run')).length;

  int opens(LocalDataIdentity identity) => logs
      .where(
        (line) =>
            line.contains('event=storage.database_key_prepare.started') &&
            line.contains('identityKind=${identity.kind.name}'),
      )
      .length;
  Future<int> count(String table) async =>
      (await database()
              .customSelect('SELECT count(*) AS n FROM $table')
              .getSingle())
          .read<int>('n');

  Future<sqlite.Database> open(LocalDataIdentity identity) async {
    final file = await AppDatabase.getDatabaseFile(identity: identity);
    final key = await DatabaseEncryptionManager.instance.readKey(identity);
    final raw = sqlite.sqlite3.open(file.path);
    unlockSqlCipherDatabase(raw, key!);
    return raw;
  }

  Future<int> traces(LocalDataIdentity identity) async {
    final raw = await open(identity);
    try {
      final rows = raw.select('SELECT count(*) FROM agent_trace_records');
      return rows.single.columnAt(0) as int;
    } finally {
      raw.close();
    }
  }

  /// Leaves one private trace in a closed partition, then makes its next open
  /// fail until the result is called.
  Future<void Function()> breakOpen(
    LocalDataIdentity identity,
    String failure,
  ) async {
    final raw = await open(identity);
    raw.execute(_insertTrace);
    if (failure == 'an unreadable key') {
      raw.close();
      keys.failDatabaseKey = true;
      return () => keys.failDatabaseKey = false;
    }
    if (failure == 'a failed upgrade') {
      raw.execute('DROP INDEX idx_hermes_desktop_notification_sequence');
      raw.execute(
        'ALTER TABLE hermes_message_bindings '
        'DROP COLUMN desktop_notification_sequence',
      );
      raw.execute('PRAGMA user_version = 73');
    }
    raw.execute('BEGIN IMMEDIATE');
    return () {
      raw.execute('ROLLBACK');
      raw.close();
    };
  }

  List<String> closeReports() => logs
      .where((line) => line.contains('event=storage.database_close.degraded'))
      .toList();

  test('a screen that reads first shares the one open of sign-out', () async {
    expect(await count('messages'), 0);
    expect(await become(_account), isTrue);
    logs.clear();

    // The screen's open is still under way when the rebuild judges it.
    Future<int>? screen;
    AppDatabase? shown;
    beforeRebuild = () async {
      final opening = keys.holdNextOpen();
      shown = database();
      screen = count('messages');
      await opening;
      Timer(const Duration(milliseconds: 50), keys.release);
    };
    bool? openedFirst;
    when(backup.recoverPendingRestore).thenAnswer((_) async {
      openedFirst ??= shown!.hasOpened;
    });

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(openedFirst, isTrue);
    expect(await screen, 0);
    expect(database(), same(shown));
    expect(opens(_guest), 1);
    expect(closeReports(), isEmpty);
  });

  test('every switch gives the new owner a usable database', () async {
    for (final identity in [_account, _guest, _account, _guest]) {
      beforeRebuild = () async => unawaited(count('messages'));
      logs.clear();
      expect(await become(identity), isTrue);
      expect(database().localDataIdentity, identity);
      expect(await count('messages'), 0);
      expect(opens(identity), 1);
    }
    // Each open reads the restore journal once. The rebuild itself never does:
    // that would be one more way for a sign-out to fail.
    expect(keys.restoreJournalReads, 4);
  });

  test('an open that fails while the rebuild judges it is replaced', () async {
    expect(await count('messages'), 0);
    expect(await become(_account), isTrue);
    AppDatabase? shown;
    Future<void>? screen;
    beforeRebuild = () async {
      final opening = keys.holdNextOpen();
      shown = database();
      screen = expectLater(count('messages'), throwsA(anything));
      await opening;
      Timer(
        const Duration(milliseconds: 50),
        () => keys.release(failing: true),
      );
    };
    logs.clear();

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    await screen;
    expect(database(), isNot(same(shown)));
    expect(await count('messages'), 0);
    expect(closeReports(), hasLength(1));
    expect(closeReports().single, contains('stage=failed_open_replaced'));
  });

  /// Two first reads of one connection. One waits for the key until
  /// [_KeyStore.release]; the other's check of the restore guard has failed.
  Future<List<Future<Object>>> overlappingReads() async {
    final opening = keys.holdNextOpen();
    keys.restoreJournalReads = 0;
    keys.secondJournalReadBegan = Completer<void>();
    keys.secondJournalRead = () async {
      await opening;
      throw StateError('synthetic journal failure');
    };
    final reads = [
      for (final table in ['messages', 'folders'])
        count(table).then<Object>((rows) => rows, onError: (Object e) => e),
    ];
    await Future.any(reads);
    return reads;
  }

  test('two reads that fail differently do not block the switch', () async {
    expect(await count('messages'), 0);
    expect(await become(_account), isTrue);
    beforeRebuild = () async {
      // The guard fails first; the connection itself then fails on the key.
      final reads = await overlappingReads();
      keys.release(failing: true);
      expect(await Future.wait(reads), everyElement(isNot(isA<int>())));
    };
    logs.clear();

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(await count('messages'), 0);
    expect(closeReports(), hasLength(1));
    expect(closeReports().single, contains('stage=failed_open_replaced'));
  });

  test('a read that fails beside a slow open keeps that open', () async {
    expect(await count('messages'), 0);
    expect(await become(_account), isTrue);
    AppDatabase? shown;
    late List<Future<Object>> reads;
    beforeRebuild = () async {
      shown = database();
      reads = await overlappingReads();
      // The switch now looks at the connection while one read still opens it.
      Timer(const Duration(milliseconds: 200), keys.release);
    };
    logs.clear();

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(await Future.wait(reads), unorderedMatches([0, isStateError]));
    expect(database(), same(shown));
    expect(closeReports(), isEmpty);
  });

  test('one failed attempt decides nothing while another one runs', () async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(database.close);
    final slow = Completer<bool>();
    final failed = database.recordOpen(Future.error(StateError('synthetic')));
    final opened = database.recordOpen(slow.future);
    await expectLater(failed, throwsStateError);
    var settled = false;
    final outcome = database.settledOpenFailure().whenComplete(
      () => settled = true,
    );
    await pumpEventQueue();
    expect(settled, isFalse);

    slow.complete(true);
    expect(await opened, isTrue);
    expect(await outcome, isNull);
  });

  test('a read that fails after the database opened changes nothing', () async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(database.close);
    final slow = Completer<bool>();
    final late = database.recordOpen(slow.future);
    expect(await database.recordOpen(Future.value(true)), isTrue);

    slow.completeError(StateError('synthetic'));
    await expectLater(late, throwsStateError);
    expect(database.openFailure, isNull);
    expect(await database.settledOpenFailure(), isNull);
  });

  test('a first read that fails during recovery is replaced', () async {
    expect(await count('messages'), 0);
    expect(await become(_account), isTrue);
    AppDatabase? shown;
    beforeRebuild = () async => shown = database();
    var recoveries = 0;
    when(backup.recoverPendingRestore).thenAnswer((_) async {
      if (++recoveries > 1) return;
      // The rebuild has already decided to keep this unopened connection.
      expect(database(), same(shown));
      keys.failDatabaseKey = true;
      await expectLater(count('messages'), throwsA(anything));
      keys.failDatabaseKey = false;
    });
    logs.clear();

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(database(), isNot(same(shown)));
    expect(await count('messages'), 0);
    expect(closeReports(), hasLength(1));
    expect(closeReports().single, contains('stage=failed_open_replaced'));
  });

  test('Try again keeps the traces of a switch that ended at once', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    clearInteractions(scheduler);
    final work = container
        .read(localDataWorkAdmissionBarrierProvider)
        .acquire(_account);
    var current = true;
    final ended = container
        .read(localDataPartitionControllerProvider.notifier)
        .switchTo(_guest, isCurrent: () => current);
    await pumpEventQueue();
    // The switch still waits for that work, before its first step.
    verifyNever(scheduler.unbindActiveIdentity);
    current = false;
    work.release();
    expect((await ended).isReady, isFalse);

    expect(await tryAgain(), isTrue, reason: logs.join('\n'));
    expect(database().localDataIdentity, _account);
    expect(await traces(_account), 1);

    // Leaving for real still erases them.
    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(await traces(_account), 0);
  });

  test('Try again keeps the traces when the rebuild never began', () async {
    expect(await become(_account), isTrue);
    expect(await count('messages'), 0);
    expect(await become(_guest), isTrue);
    // The step between the owner change and the rebuild cannot read this.
    final preferences = await SharedPreferences.getInstance();
    final setting = localDataSyncConfirmationPreferenceKey(_account);
    await preferences.setString(setting, 'not a flag');
    Future<int>? screen;
    final early = container.listen(
      localDataIdentityProvider,
      (_, _) => screen = database()
          .customStatement(_insertTrace)
          .then((_) => count('messages')),
    );
    var rebuilds = 0;
    beforeRebuild = () async => rebuilds++;

    expect(await become(_account), isFalse);
    expect(await screen, 0);
    early.close();
    expect(await tryAgain(), isFalse);
    expect(rebuilds, 0);
    expect(await traces(_account), 1);

    await preferences.remove(setting);
    expect(await tryAgain(), isTrue, reason: logs.join('\n'));
    expect(await count('messages'), 0);
    expect(await traces(_account), 1);

    // Leaving for real still erases them.
    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(await traces(_account), 0);
  });

  test('signing back in after a sign-out that stopped keeps traces', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    // This step runs before the database closes.
    when(scheduler.unbindActiveIdentity).thenThrow(StateError('synthetic'));
    expect(await become(_guest), isFalse);
    when(scheduler.unbindActiveIdentity).thenAnswer((_) async {});

    expect(await become(_account), isTrue, reason: logs.join('\n'));
    expect(await traces(_account), 1);

    // Leaving for real still erases them.
    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(await traces(_account), 0);
  });

  /// A sign-out that stops before the close, then a return that closes the
  /// database, keeps its trace and stops before anything opens it again.
  Future<void> stopReturning() async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    when(scheduler.unbindActiveIdentity).thenThrow(StateError('synthetic'));
    expect(await become(_guest), isFalse);
    when(scheduler.unbindActiveIdentity).thenAnswer((_) async {});
    when(backup.recoverPendingRestore).thenThrow(StateError('synthetic'));
    expect(await become(_account), isFalse);
    when(backup.recoverPendingRestore).thenAnswer((_) async {});
    expect(database().hasOpened, isFalse);
    expect(await traces(_account), 1);
    logs.clear();
  }

  for (final unfinished in [false, true]) {
    test('leaving${unfinished ? ' beside an unfinished restore' : ''} after a '
        'stopped return leaves the traces to their owner', () async {
      await stopReturning();
      final storage = SecureStorageService(localDataIdentity: _account);
      if (unfinished) {
        await storage.writePendingBackupRestoreTransaction('unfinished');
      }
      // This connection never opened, so nothing is asked of it now.
      expect(await become(_guest), isTrue, reason: logs.join('\n'));
      expect(closeReports(), isEmpty);
      expect(await traces(_account), 1);

      await storage.deletePendingBackupRestoreTransaction();
      expect(await become(_account), isTrue, reason: logs.join('\n'));
      expect(await shown(), 1);
    });
  }

  test('leaving goes on from a database a stopped return had closed', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    when(scheduler.unbindActiveIdentity).thenThrow(StateError('synthetic'));
    expect(await become(_guest), isFalse);
    when(scheduler.unbindActiveIdentity).thenAnswer((_) async {});
    // The return closes the database, then cannot save its owner.
    identities.fail = true;
    expect(await become(_account), isFalse);
    identities.fail = false;

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(closeReports(), isEmpty);
    expect(await become(_account), isTrue, reason: logs.join('\n'));
    expect(await shown(), 1);
  });

  test('a switch cancelled while it closes loses only the traces', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    await cancelLeaving();
    expect(await traces(_account), 0);
    await database().customStatement(_insertTrace);
    expect(await shown(), 1);
  });

  test('traces that cannot go stay with their owner', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    await database().customStatement(
      'CREATE TRIGGER held BEFORE DELETE ON agent_trace_records '
      "BEGIN SELECT RAISE(ABORT, 'synthetic'); END",
    );
    logs.clear();

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(closeReports(), hasLength(1));
    expect(closeReports().single, contains('stage=left_without_trace_erasure'));
    expect(await shown(), 0);
    logs.clear();

    expect(await become(_account), isTrue, reason: logs.join('\n'));
    expect(closeReports(), isEmpty);
    expect(await shown(), 1);

    await database().customStatement('DROP TRIGGER held');
    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(await traces(_account), 0);
  });

  test('a file that stays never closes as done with its traces', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    await database().customStatement(
      'CREATE TRIGGER held BEFORE DELETE ON agent_trace_records '
      "BEGIN SELECT RAISE(ABORT, 'synthetic'); END",
    );
    final hooks = container.read(localDataPartitionHooksProvider);
    // Undoing a restore expects this file to be discarded, but none was
    // installed over it.
    await expectLater(
      RestoreGuard.discard(hooks.closeDatabaseIfActive),
      throwsStateError,
    );
    await expectLater(hooks.closeDatabaseIfActive(), throwsA(anything));
    expect(await traces(_account), 1);
  });

  test('leaving waits only a while for the erasure', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    // Another write gets the connection first and keeps it longer than that.
    // Closing then ends it.
    final leaving = database();
    leaving.addPrivateTraceCleanupHook(
      (_, _) => leaving
          .transaction(() => Future<void>.delayed(const Duration(seconds: 8)))
          .ignore(),
    );

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(closeReports(), hasLength(1));
    expect(closeReports().single, contains('stage=left_without_trace_erasure'));
    expect(await become(_account), isTrue, reason: logs.join('\n'));
    expect(await shown(), 1);
  });

  // On master a connection still at this check closed at once.
  test('leaving never waits for a read that may not open yet', () async {
    expect(await become(_account), isTrue);
    await database().close();
    container.invalidate(databaseProvider);
    keys.silentJournal = true;
    logs.clear();
    count('messages').ignore();
    await keys.silenced.future;

    final left = become(_guest).timeout(const Duration(seconds: 5));
    expect(await left, isTrue, reason: logs.join('\n'));
    expect(opens(_account), 0);
    expect(closeReports(), isEmpty);
    expect(await count('messages'), 0);
  });

  test('entering never waits for a read that may not open yet', () async {
    beforeRebuild = () async {
      beforeRebuild = null;
      keys.silentJournal = true;
      count('messages').ignore();
      await keys.silenced.future;
      throw StateError('synthetic rebuild failure');
    };
    expect(await become(_account), isFalse);

    // The old read has no answer yet; the owner must not wait for it either.
    final entered = tryAgain().timeout(const Duration(seconds: 5));
    expect(await entered, isTrue, reason: logs.join('\n'));
    expect(await count('messages'), 0);
    expect(opens(_account), 1);
  });

  test('leaving never opens the database it left', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    expect(await shown(), 1);
    logs.clear();
    // Whoever asked for this key now would wait forever.
    keys.silent = _account;

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(opens(_account), 0);
    final other = LocalDataIdentity.authenticated('another-owner');
    expect(await become(other), isTrue, reason: logs.join('\n'));
    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    keys.silent = null;
    expect(await traces(_account), 0);
  });

  test('leaving waits for a first read and then erases', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    await database().close();
    container.invalidate(databaseProvider);
    final reached = keys.holdNextOpen();
    final screen = count('messages');
    await reached;

    final left = become(_guest);
    Timer(const Duration(milliseconds: 200), keys.release);
    expect(await left, isTrue, reason: logs.join('\n'));
    expect(await screen, 0);
    expect(await traces(_account), 0);
  });

  test('signing back in after a rebuild that failed keeps traces', () async {
    expect(await become(_account), isTrue);
    when(backup.recoverPendingRestore).thenThrow(StateError('synthetic'));
    final result = await container
        .read(localDataPartitionControllerProvider.notifier)
        .runQuiescentMaintenance(
          expectedIdentity: _account,
          isCurrent: () => true,
          mutate: () async {},
          finalize: () async {},
        );
    expect(result.success, isFalse);
    when(backup.recoverPendingRestore).thenAnswer((_) async {});
    await database().customStatement(_insertTrace);

    expect(await become(_account), isTrue, reason: logs.join('\n'));
    expect(await traces(_account), 1);
  });

  test('Try again keeps the traces of an owner it already opened', () async {
    expect(await count('messages'), 0);
    expect(await become(_account), isTrue);
    beforeRebuild = () async => database().customStatement(_insertTrace);
    var recoveries = 0;
    when(backup.recoverPendingRestore).thenAnswer((_) async {
      if (++recoveries < 3) throw StateError('synthetic recovery failure');
    });

    expect(await become(_guest), isFalse);
    beforeRebuild = null;
    expect(await tryAgain(), isFalse);
    expect(await count('messages'), 0);
    expect(await tryAgain(), isTrue, reason: logs.join('\n'));
    expect(await traces(_guest), 1);

    // Leaving for real still erases them.
    expect(await become(_account), isTrue, reason: logs.join('\n'));
    expect(await traces(_guest), 0);
  });

  for (final failure in [
    'a locked file',
    'an unreadable key',
    'a failed upgrade',
  ]) {
    test('Try again opens the same owner once after $failure', () async {
      expect(await count('messages'), 0);
      expect(await become(_account), isTrue);
      final repair = await breakOpen(_guest, failure);
      expect(await become(_guest), isFalse);
      expect(await tryAgain(), isFalse);
      repair();
      logs.clear();

      expect(await tryAgain(), isTrue, reason: logs.join('\n'));
      expect(database().localDataIdentity, _guest);
      expect(await count('messages'), 0);
      expect(opens(_guest), 1);
      expect(closeReports(), isEmpty);
      expect(await traces(_guest), 1);
    });

    test('a screen that met $failure does not block the switch', () async {
      expect(await count('messages'), 0);
      expect(await become(_account), isTrue);
      final repair = await breakOpen(_guest, failure);
      beforeRebuild = () async {
        await expectLater(count('messages'), throwsA(anything));
        repair();
      };
      logs.clear();

      expect(await become(_guest), isTrue, reason: logs.join('\n'));
      expect(await count('messages'), 0);
      expect(closeReports(), hasLength(1));
      expect(closeReports().single, contains('stage=failed_open_replaced'));
      // The stage only: the open's error is counted where it was met.
      expect(closeReports().single, isNot(contains('errorType=')));
      expect(await traces(_guest), 1);
    });

    test('leaving after $failure opens nothing', () async {
      expect(await become(_account), isTrue);
      expect(await become(_guest), isTrue);
      final repair = await breakOpen(_account, failure);
      expect(await become(_account), isFalse);
      repair();
      logs.clear();

      // The connection that failed cannot erase, and nothing waits for a new
      // one, for example for a long upgrade.
      expect(await become(_guest), isTrue, reason: logs.join('\n'));
      expect(opens(_account), 0);
      expect(closeReports(), isEmpty);
      expect(await traces(_account), 1);

      expect(await become(_account), isTrue, reason: logs.join('\n'));
      expect(await shown(), 1);
      expect(await become(_guest), isTrue, reason: logs.join('\n'));
      expect(await traces(_account), 0);
    });
  }

  test('Try again finishes leaving a database it already closed', () async {
    expect(await become(_account), isTrue);
    expect(await count('messages'), 0);
    await database().customStatement(_insertTrace);
    identities.fail = true;
    expect(await become(_guest), isFalse);
    identities.fail = false;

    expect(await tryAgain(), isTrue, reason: logs.join('\n'));
    expect(await traces(_account), 0);
    expect(database().localDataIdentity, _guest);
    expect(await count('messages'), 0);
    expect(closeReports(), isEmpty);
  });

  /// Installs a backup over [_account], whose own database is then only the
  /// rollback copy. This process still remembers the restore.
  Future<File> installBackup() async {
    Future<void> folder(AppDatabase target, String name) =>
        target.into(target.folders).insert(FoldersCompanion.insert(name: name));
    final file = await AppDatabase.getDatabaseFile(identity: _account);
    final copy = File('${file.parent.path}/copy.sqlite');
    await copy.parent.create(recursive: true);
    final archived = AppDatabase.forTesting(NativeDatabase(copy));
    await folder(archived, 'from the backup');
    await archived.close();
    final original = AppDatabase(identity: _account);
    await folder(original, 'only on this device');
    await original.closeAndReplace(copy);
    addTearDown(
      () => AppDatabase.clearInProcessInstalledRestoreMarkers([
        file.absolute.path,
      ]),
    );
    return file;
  }

  Future<List<String>> folders() async => [
    for (final row in await database().select(database().folders).get())
      row.name,
  ];

  test('leaving writes nothing to a restore still to decide', () async {
    expect(await become(_account), isTrue);
    await database().close();
    container.invalidate(databaseProvider);
    await installBackup();
    expect(await folders(), ['from the backup']);
    await database().customStatement(_insertTrace);

    expect(await become(_guest), isTrue, reason: logs.join('\n'));
    expect(closeReports(), isEmpty);
    expect(await traces(_account), 1);
  });

  test('Try again keeps the original of an unfinished restore', () async {
    final file = await installBackup();
    // The app died here: only the files know about the installed copy.
    AppDatabase.clearInProcessInstalledRestoreMarkers([file.absolute.path]);
    when(backup.recoverPendingRestore).thenAnswer((_) async {
      if (keys.failDatabaseKey) throw StateError('synthetic key store failure');
      if (!File('${file.path}.restore-rollback').existsSync()) {
        throw StateError('the original is gone');
      }
      await AppDatabase.rollbackPreservedInstalledRestore(file, _account);
    });

    keys.failDatabaseKey = true;
    beforeRebuild = () async =>
        expectLater(count('messages'), throwsA(anything));
    expect(await become(_account), isFalse);
    beforeRebuild = null;
    keys.failDatabaseKey = false;

    expect(await tryAgain(), isTrue, reason: logs.join('\n'));
    expect(await folders(), ['only on this device']);
  });

  test('a restore of this run gets the file closed, then a new open', () async {
    final file = await installBackup();
    AppDatabase? shown;
    var closed = false;
    beforeRebuild = () async {
      shown = database();
      expect(await folders(), ['from the backup']);
      shown!.addBeforeCloseHook(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        closed = true;
      });
    };
    when(backup.recoverPendingRestore).thenAnswer((_) async {
      expect(closed, isTrue, reason: 'recovery moved a file still in use');
      await AppDatabase.rollbackPreservedInstalledRestore(file, _account);
    });

    expect(await become(_account), isTrue, reason: logs.join('\n'));
    expect(database(), isNot(same(shown)));
    expect(await folders(), ['only on this device']);
  });

  test('a slow first read never reaches a restore still to decide', () async {
    final file = await installBackup();
    final paths = PathProviderPlatform.instance as _Paths;
    final held = Completer<void>();
    void release() {
      paths.held = null;
      if (!held.isCompleted) held.complete();
    }

    Future<void>? screen;
    beforeRebuild = () async {
      AppDirectories.clearCache();
      paths.held = held;
      screen = expectLater(
        folders(),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      // A switch that waits for this read gets its answer in the end.
      final fallback = Timer(const Duration(seconds: 2), release);
      addTearDown(fallback.cancel);
    };
    when(backup.recoverPendingRestore).thenAnswer((_) async {
      release();
      await screen;
      await AppDatabase.rollbackPreservedInstalledRestore(file, _account);
    });

    expect(await become(_account), isTrue, reason: logs.join('\n'));
    expect(await folders(), ['only on this device']);
  });

  test('a slow first read never reaches a restore being undone', () async {
    expect(await become(_account), isTrue);
    final original = database();
    await original
        .into(original.folders)
        .insert(FoldersCompanion.insert(name: 'only on this device'));
    final file = await AppDatabase.getDatabaseFile(identity: _account);
    final copy = File('${file.parent.path}/copy.sqlite');
    final archived = AppDatabase.forTesting(NativeDatabase(copy));
    await archived
        .into(archived.folders)
        .insert(FoldersCompanion.insert(name: 'from the backup'));
    await archived.close();

    final paths = PathProviderPlatform.instance as _Paths;
    final held = Completer<void>();
    void release() {
      paths.held = null;
      if (!held.isCompleted) held.complete();
    }

    Future<void>? screen;
    beforeRebuild = () async {
      beforeRebuild = null;
      container.invalidate(databaseProvider);
      AppDirectories.clearCache();
      paths.held = held;
      screen = expectLater(
        folders(),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      // A close that waits for this read gets its answer in the end.
      final fallback = Timer(const Duration(seconds: 2), release);
      addTearDown(fallback.cancel);
      throw StateError('synthetic rebuild failure');
    };
    final result = await container
        .read(localDataPartitionControllerProvider.notifier)
        .replaceActiveDatabase(
          install: () => original.closeAndReplace(copy),
          canResumePreviousDatabase: (_) => false,
          rollbackSidecars: () async {
            release();
            await screen;
          },
        );

    expect(result.recoveredPreviousDatabase, isTrue, reason: logs.join('\n'));
    expect(await folders(), ['only on this device']);
  });

  test('Try again erases the traces Start fresh could not', () async {
    expect(await become(_account), isTrue);
    await database().customStatement(_insertTrace);
    final holder = await open(_account);
    holder.execute('BEGIN IMMEDIATE');
    var mutations = 0;
    final result = await container
        .read(localDataPartitionControllerProvider.notifier)
        .runQuiescentMaintenance(
          expectedIdentity: _account,
          isCurrent: () => true,
          mutate: () async => mutations++,
          finalize: () async {},
        );
    expect(result.success, isFalse);
    holder.execute('ROLLBACK');
    holder.close();
    expect(await traces(_account), 1);

    expect(await tryAgain(), isTrue, reason: logs.join('\n'));
    expect(mutations, greaterThan(0));
    expect(await traces(_account), 0);
  });

  test('a late reader cannot open a database that left unopened', () async {
    expect(await become(_account), isTrue);
    expect(await count('messages'), 0);
    container.invalidate(databaseProvider);
    final unused = database();
    identities.fail = true;
    expect(await become(_guest), isFalse);

    await expectLater(
      unused.customSelect('SELECT 1').get(),
      throwsA(isA<LocalDataWorkAdmissionException>()),
    );
    expect(unused.hasOpened, isFalse);
    identities.fail = false;

    expect(await tryAgain(), isTrue, reason: logs.join('\n'));
    expect(database().localDataIdentity, _guest);
    expect(await count('messages'), 0);
  });
}
