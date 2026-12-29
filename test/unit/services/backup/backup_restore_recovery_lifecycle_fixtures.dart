// SPDX-License-Identifier: MIT
part of 'backup_service_test.dart';

void _registerRestoreRecoveryLifecycleTests({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required Directory Function() temporaryRoot,
  required SecureStorageService Function() secure,
  required Future<String> Function() fixture,
  required Future<void> Function(
    Directory,
    LocalDataIdentity,
    void Function(BackupRestoreCrashPoint)?,
  )
  destination,
  required void Function(
    Future<void> Function()?,
    Future<void> Function()?,
    Future<void> Function()?,
  )
  hooks,
  required void Function(Future<void> Function()?) holdJournalRead,
}) {
  Future<void> expectOriginal() async {
    expect(
      (await database()
              .customSelect('SELECT title FROM conversations')
              .getSingle())
          .read<String>('title'),
      'original database',
    );
  }

  test(
    'held recovery journal read reserves partition before a new restore',
    () async {
      final archive = await fixture();
      final read = Completer<void>();
      final resume = Completer<void>();
      holdJournalRead(() async {
        if (!read.isCompleted) read.complete();
        await resume.future;
      });
      final recovering = backup().recoverPendingRestore();
      addTearDown(() async {
        holdJournalRead(null);
        if (!resume.isCompleted) resume.complete();
        await recovering.timeout(const Duration(seconds: 10));
      });
      await read.future.timeout(const Duration(seconds: 10));
      final blocked = await backup().restoreFromFile(filePath: archive);
      expect(blocked.success, isFalse);
      expect(blocked.error, contains('recovery is still in progress'));
      resume.complete();
      await recovering;
      holdJournalRead(null);
      final retried = await backup().restoreFromFile(filePath: archive);
      expect(retried.success, isTrue, reason: retried.error);
    },
  );

  test(
    'held cleanup reserves recovery and concurrent callers await completion',
    () async {
      final archive = await fixture();
      final partition = Directory(
        p.join(temporaryRoot().path, 'tmp', 'unboundchat_backup', 'guest'),
      );
      await partition.create(recursive: true);
      final plaintext = File(p.join(partition.path, 'abandoned.sqlite'));
      await plaintext.writeAsString('owned abandoned plaintext');
      final started = Completer<void>();
      final resume = Completer<void>();
      final recovering = IOOverrides.runWithIOOverrides(
        () => backup().recoverPendingRestore(),
        _RestoreCleanupOverrides(
          partition.path,
          wait: resume.future,
          started: started,
          beforeDelete: () => backup().recoverPendingRestore(),
        ),
      );
      addTearDown(() async {
        if (!resume.isCompleted) resume.complete();
        await recovering.timeout(const Duration(seconds: 10));
      });
      await started.future.timeout(const Duration(seconds: 10));
      var joinedComplete = false;
      final joined = backup().recoverPendingRestore().then((_) {
        joinedComplete = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(joinedComplete, isFalse);
      final blocked = await backup().restoreFromFile(filePath: archive);
      expect(blocked.success, isFalse);
      expect(blocked.error, contains('recovery is still in progress'));
      expect(await plaintext.exists(), isTrue);
      resume.complete();
      await Future.wait([recovering, joined]);
      expect(joinedComplete, isTrue);
      expect(await partition.exists(), isFalse);
      final retried = await backup().restoreFromFile(filePath: archive);
      expect(retried.success, isTrue, reason: retried.error);
    },
  );

  test('live pre-journal recovery preserves admitted source bytes', () async {
    final archive = await fixture();
    final device = Directory(p.join(temporaryRoot().path, 'live-stage-device'));
    await destination(device, const LocalDataIdentity.guest(), null);
    await insertTestConversation(database(), title: 'original database');
    final held = _RestoreWriteOverrides('source', hold: true);
    final pending = IOOverrides.runWithIOOverrides(
      () => backup().restoreFromFile(filePath: archive),
      held,
    );
    addTearDown(() async {
      if (!held.resume.isCompleted) held.resume.complete();
      await pending.timeout(const Duration(seconds: 10));
    });
    await held.written.future.timeout(const Duration(seconds: 10));
    expect(await secure().readPendingBackupRestoreTransaction(), isNull);
    expect(await held.file!.exists(), isTrue);
    await backup().recoverPendingRestore();
    expect(await held.file!.exists(), isTrue);
    held.resume.complete();
    final result = await pending;
    expect(result.success, isTrue, reason: result.error);
    expect(held.failures, 1);
  });

  test(
    'live journal recovery waits for held installation and controlled rebuild',
    () async {
      final archive = await fixture();
      final device = Directory(
        p.join(temporaryRoot().path, 'held-install-device'),
      );
      await destination(device, const LocalDataIdentity.guest(), null);
      await insertTestConversation(database(), title: 'original database');
      final held = _RestoreWriteOverrides('install', hold: true);
      var controlledRecoveries = 0;
      hooks(null, () async {
        await backup().recoverPendingRestore();
        controlledRecoveries++;
        expect(await held.file!.exists(), isTrue);
      }, null);
      final pending = IOOverrides.runWithIOOverrides(
        () => backup().restoreFromFile(filePath: archive),
        held,
      );
      addTearDown(() async {
        if (!held.resume.isCompleted) held.resume.complete();
        await pending.timeout(const Duration(seconds: 10));
      });
      await held.written.future.timeout(const Duration(seconds: 10));
      final encoded = await secure().readPendingBackupRestoreTransaction();
      expect(encoded, isNotNull);
      final assets =
          (jsonDecode(encoded!) as Map<String, dynamic>)['assets'] as List;
      final workspace = assets.last as Map<String, dynamic>;
      final active = Directory(workspace['active'] as String);
      expect(active.listSync(recursive: true).whereType<File>(), isNotEmpty);
      await backup().recoverPendingRestore();
      expect(await secure().readPendingBackupRestoreTransaction(), encoded);
      expect(active.listSync(recursive: true).whereType<File>(), isNotEmpty);
      expect(await held.file!.exists(), isTrue);
      held.resume.complete();
      final result = await pending;
      expect(result.success, isTrue, reason: result.error);
      expect(controlledRecoveries, 1);
      hooks(null, null, null);
    },
  );

  test(
    'controlled rebuild with no journal preserves live installation temp',
    () async {
      final archive = await fixture();
      final device = Directory(
        p.join(temporaryRoot().path, 'null-journal-rebuild-device'),
      );
      await destination(device, const LocalDataIdentity.guest(), null);
      await insertTestConversation(database(), title: 'original database');
      var observed = false;
      hooks(null, () async {
        final partition = Directory(
          p.join(device.path, 'tmp', 'unboundchat_backup', 'guest'),
        );
        final candidate = partition
            .listSync(recursive: true)
            .whereType<File>()
            .singleWhere(
              (file) => p
                  .split(file.path)
                  .any(
                    (part) => RegExp(
                      r'^install-[0-9]+-[0-9]+-[0-9]+$',
                    ).hasMatch(part),
                  ),
            );
        await secure().deletePendingBackupRestoreTransaction();
        await backup().recoverPendingRestore();
        expect(await candidate.exists(), isTrue);
        observed = true;
      }, null);
      final result = await backup().restoreFromFile(filePath: archive);
      expect(result.success, isTrue, reason: result.error);
      expect(observed, isTrue);
      hooks(null, null, null);
    },
  );

  test('live recovery blocks unrelated caller during rollback close', () async {
    final archive = await fixture();
    final device = Directory(
      p.join(temporaryRoot().path, 'held-rollback-device'),
    );
    await destination(device, const LocalDataIdentity.guest(), null);
    await insertTestConversation(database(), title: 'original database');
    final closed = Completer<void>();
    final resume = Completer<void>();
    var closes = 0;
    var rebuilds = 0;
    hooks(
      () async {
        if (++closes == 2) {
          closed.complete();
          await resume.future;
        }
      },
      () async {
        if (++rebuilds == 1) {
          throw StateError('simulated provider rebuild failure');
        }
        await backup().recoverPendingRestore();
      },
      null,
    );
    final pending = backup().restoreFromFile(filePath: archive);
    addTearDown(() async {
      if (!resume.isCompleted) resume.complete();
      await pending.timeout(const Duration(seconds: 10));
      hooks(null, null, null);
    });
    await closed.future.timeout(const Duration(seconds: 10));
    final encoded = await secure().readPendingBackupRestoreTransaction();
    expect(encoded, isNotNull);
    final assets =
        (jsonDecode(encoded!) as Map<String, dynamic>)['assets'] as List;
    final active = Directory((assets.last as Map)['active'] as String);
    final files = active.listSync(recursive: true).whereType<File>().toList();
    expect(files, isNotEmpty);
    final bytes = await files.single.readAsBytes();
    await backup().recoverPendingRestore();
    expect(await secure().readPendingBackupRestoreTransaction(), encoded);
    expect(await files.single.readAsBytes(), bytes);
    resume.complete();
    final result = await pending;
    expect(result.success, isFalse);
    expect(rebuilds, 2);
    expect(closes, 2);
    hooks(null, null, null);
  });

  test(
    'failed replacement quiescence blocks closure and rebuilt recovery',
    () async {
      final archive = await fixture();
      final device = Directory(
        p.join(temporaryRoot().path, 'prepare-recovery-device'),
      );
      await destination(device, const LocalDataIdentity.guest(), null);
      await insertTestConversation(database(), title: 'original database');
      var recoveries = 0;
      var closes = 0;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      hooks(
        () async {
          closes++;
        },
        () async {
          await backup().recoverPendingRestore();
          recoveries++;
        },
        () async {
          throw StateError('simulated backup quiescence failure');
        },
      );
      final result = await backup().restoreFromFile(filePath: archive);
      expect(result.success, isFalse);
      // Unjoined quiescence cannot grant native-close or graph-rebuild
      // authority. This hook fails before replacement preparation starts.
      expect(closes, 0);
      expect(recoveries, 0);
      expect(
        logs,
        contains(contains('event=storage.database_replacement.failed')),
      );
      expect(logs, contains(contains('stage=quiescing_backups')));
      expect(await secure().readPendingBackupRestoreTransaction(), isNull);
      await expectOriginal();
      hooks(null, null, null);
    },
  );
}
