// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart' hide test;
import 'package:flutter_test/flutter_test.dart' as test_api show test;
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/main.dart' as startup;
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/retention/chat_retention_provider.dart';
import 'package:unboundchat/services/retention/chat_retention_service.dart';
import 'package:unboundchat/services/retention/restored_chats_hold.dart';

import '../../../helpers/backup_restore_fixture.dart';
import '../../../helpers/joined_test_body.dart';
import '../../../helpers/test_data_builders.dart';

late JoinedTestBody _bodyOwner;

void test(String description, FutureOr<void> Function() body) {
  test_api.test(description, () => _bodyOwner.run(body));
}

const _off = ChatRetentionSettings();
const _week = ChatRetentionSettings(enabled: true);
const _quarter = ChatRetentionSettings(
  enabled: true,
  period: ChatRetentionPeriod.ninetyDays,
  excludeBookmarked: false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Phone phone;

  setUp(() async {
    _bodyOwner = JoinedTestBody();
    phone = _Phone();
    await phone.fixture.initialize();
    final reminders = phone.fixture.reminders;
    when(reminders.listUnrestricted).thenAnswer((_) async => []);
    when(reminders.reconcileVisibility).thenAnswer((_) async {});
  });
  tearDown(() async {
    await _bodyOwner.join();
    AppLogger.instance.clearSessionSink();
    await phone.fixture.close();
  });

  for (final (name, device, backup) in [
    ('off, backup on', _off, _week),
    ('on, backup off', _quarter, _off),
    ('on, backup on with another period', _quarter, _week),
  ]) {
    test('a restore keeps the cleanup rule of the device: $name', () async {
      await phone.receiveBackup(oldRule: backup);
      await phone.choose(device);

      await phone.restore();
      expect(await phone.rule(), _sameRule(device));

      await phone.restart();
      expect(await phone.rule(), _sameRule(device));
    });
  }

  test('a new device keeps the cleanup off after one restore and after '
      'another', () async {
    await phone.receiveBackup(oldRule: _week);

    for (var restore = 0; restore < 2; restore++) {
      await phone.restore();
      expect(await phone.rule(), _sameRule(_off));
      expect(await phone.startupCleanup(), 0);
      await phone.restart();
      expect(await phone.rule(), _sameRule(_off));
    }
  });

  test('a rule that Cloud Sync turned off stays off', () async {
    await phone.receiveBackup(oldRule: _week);
    await phone.receiveSynced(_off);

    await phone.restore();

    expect(await phone.rule(), _sameRule(_off));
  });

  test('a cancelled restore does not bring back a rule that changed '
      'meanwhile', () async {
    await phone.receiveBackup(oldRule: _week);
    await phone.choose(_week);
    final cancel = RestoreCancellationToken();
    final preferences = await SharedPreferences.getInstance();
    AppLogger.instance.installSessionSink((line) {
      if (!line.contains('phase=preferences_restored')) return;
      unawaited(
        preferences.setString('chat_retention_policy', _record(_quarter)),
      );
      cancel.cancel();
    });

    final result = await phone.fixture.backup.restoreFromFile(
      filePath: phone.backupPath,
      cancellationToken: cancel,
    );

    expect(result.success, isFalse);
    expect(result.errorType, BackupErrorType.cancelled);
    expect(await phone.stored('chat_retention_policy'), _record(_quarter));
  });

  test('a rule that cannot be read is not replaced', () async {
    await phone.receiveBackup(oldRule: _week);
    await phone.setStored('chat_retention_policy', '{');

    await phone.restore();

    expect(await phone.stored('chat_retention_policy'), '{');
    await phone.restart();
    await expectLater(phone.startupCleanup(), throwsA(anything));
    expect(await phone.chats(), ['old backup chat']);
  });

  test(
    'a new backup carries neither the rule nor the restore record',
    () async {
      await phone.receiveBackup();
      await phone.choose(_week);
      await phone.restore();
      await phone.restart();
      expect(await phone.startupCleanup(), 0);
      expect(await phone.restoreRecords(phone.fixture.database), 1);

      final written = await phone.fixture.backup.createBackup(
        customPath: phone.fixture.root.path,
        options: const BackupOptions(includeApiKeys: false),
      );
      expect(written.success, isTrue, reason: written.error);
      final content = await BackupFileService().extractArchive(
        await BackupEncryptionService().extractBackupData(
          fileData: File(written.filePath!).readAsBytesSync(),
        ),
      );

      expect(
        content.preferences.keys.where((key) => key.contains('retention')),
        isEmpty,
      );
      expect(
        latin1.decode(content.databaseData),
        isNot(contains('restored_chats')),
      );
      final copy = File(p.join(phone.fixture.root.path, 'copy.sqlite'))
        ..writeAsBytesSync(content.databaseData);
      await AppDatabase.editBackupSnapshot(copy, (database) async {
        expect(await phone.restoreRecords(database), 0);
      });
      expect(await phone.restoreRecords(phone.fixture.database), 1);
    },
  );

  test('restored chats survive the next starts, and the button deletes them '
      'at once', () async {
    await phone.receiveBackup();
    await phone.choose(_week);
    await phone.restore();
    final lines = <String>[];
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
    addTearDown(() => debugPrint = print);

    for (var start = 0; start < 3; start++) {
      expect(await phone.startupCleanup(), 0);
      expect(await phone.chats(), ['old backup chat']);
      await phone.restart();
    }
    expect(
      lines.where((line) => line.contains('reason=restored_chats_wait')),
      hasLength(3),
    );

    expect(
      await phone.fixture.container
          .read(chatRetentionServiceProvider)
          .executeCleanup(),
      1,
    );
    expect(await phone.chats(), isEmpty);
  });

  test('a cleanup in the same run, at the first moment the restored chats '
      'open, deletes nothing', () async {
    await phone.receiveBackup();
    await phone.choose(_week);
    // The app starts its cleanup again when the restored data is ready, while
    // the person still sees that the restore is complete.
    Future<int>? cleanup;
    ChatRetentionSettings? seen;
    phone.fixture.container.listen(localDataPartitionControllerProvider, (
      previous,
      next,
    ) {
      if (previous?.isReady ?? true) return;
      if (!next.isReady) return;
      cleanup ??= () async {
        seen = await phone.rule();
        return phone.startupCleanup();
      }();
    });

    await phone.restore();

    expect(await cleanup, 0);
    expect(seen, _sameRule(_week));
    expect(await phone.startupCleanup(), 0);
    expect(await phone.chats(), ['old backup chat']);
  });

  for (final (name, turnOn) in [
    ('by the person', (_Phone phone) => phone.choose(_week)),
    ('by Cloud Sync', (_Phone phone) => phone.receiveSynced(_week)),
  ]) {
    test('a rule turned on $name after the restore waits as well', () async {
      await phone.receiveBackup();
      await phone.restore();
      await turnOn(phone);

      for (var start = 0; start < 2; start++) {
        expect(await phone.startupCleanup(), 0);
        expect(await phone.chats(), ['old backup chat']);
        await phone.restart();
      }
    });
  }

  test('starts under a switched-off rule do not count towards the '
      'wait', () async {
    await phone.receiveBackup();
    await phone.restore();
    final database = phone.fixture.database;
    await database.customUpdate(
      'UPDATE app_data_migrations SET details_json = ? '
      "WHERE migration_key = 'chat_retention_restored_chats_v1'",
      variables: [Variable.withString('{"waitedMs":0,"seenAtMs":0}')],
    );

    for (var start = 0; start < 3; start++) {
      expect(await phone.startupCleanup(), 0);
    }

    final record = await database
        .customSelect(
          'SELECT details_json FROM app_data_migrations '
          "WHERE migration_key = 'chat_retention_restored_chats_v1'",
        )
        .getSingle();
    expect(record.read<String>('details_json'), '{"waitedMs":0,"seenAtMs":0}');
  });

  test('a rule that Cloud Sync turns on during the cleanup cannot skip the '
      'wait', () async {
    await phone.receiveBackup();
    await phone.restore();

    // The rule arrives a little later in every round.
    for (var turns = 0; turns < 40; turns++) {
      await phone.receiveSynced(_off);
      final cleanup = phone
          .startupCleanup()
          .then<Object>((count) => count)
          .catchError((Object error) => error);
      for (var turn = 0; turn < turns; turn++) {
        await Future<void>.value();
      }
      await phone.receiveSynced(_week);
      expect(
        await cleanup,
        anyOf(0, isA<ChatRetentionPolicyUnavailable>()),
        reason: '$turns',
      );
      expect(await phone.chats(), ['old backup chat'], reason: '$turns');
    }
  });

  for (final (name, backup) in [('on', _week), ('off', _off)]) {
    test('a crash right after the restore committed deletes nothing at the '
        'next starts, backup rule $name', () async {
      await phone.receiveBackup(oldRule: backup);
      await phone.choose(_week);

      final crash = phone.captureAt('phase=committed');
      await phone.restore();
      await phone.crashBackTo(await crash);

      for (var start = 0; start < 2; start++) {
        expect(await phone.startupCleanup(), 0);
        expect(await phone.chats(), ['old backup chat']);
        expect(await phone.rule(), _sameRule(_week));
        await phone.restart();
      }
    });
  }

  test('a restore cut before its commit leaves the own chats, rule and '
      'cleanup as they were', () async {
    await phone.receiveBackup(oldRule: _off);
    await phone.addChat('own old chat', ageDays: 20);
    await phone.addChat('own new chat', ageDays: 1);
    await phone.choose(_week);

    final crash = phone.captureAt('phase=preferences_restored');
    await phone.restore();
    await phone.crashBackTo(await crash);

    expect(await phone.rule(), _sameRule(_week));
    expect(await phone.startupCleanup(), 1);
    expect(await phone.chats(), ['own new chat']);
  });

  for (final (name, device, backup) in [
    ('off', {_policy: _record(_off)}, {_policy: _record(_week)}),
    ('on', {_policy: _record(_week)}, {_policy: _record(_quarter)}),
    ('never chosen', const <String, Object>{}, _weekInOldestFormat),
  ]) {
    test('a restore that an older version left unfinished gives the own chats '
        'their own rule back: $name', () async {
      await phone.receiveBackup();
      await phone.addChat('own old chat', ageDays: 20);

      final crash = phone.captureAt('phase=preferences_restored');
      await phone.restore();
      await phone.crashBackTo(
        await crash,
        change: () => phone.asOlderVersion(rule: device, backupRule: backup),
      );

      expect(await phone.storedRule(), device);
      expect(await phone.restoreRecords(phone.fixture.database), 0);
      expect(await phone.startupCleanup(), name == 'on' ? 1 : 0);
      expect(await phone.chats(), name == 'on' ? isEmpty : ['own old chat']);
      expect(phone.journal, isNull);
    });
  }

  for (final (name, phase, databaseUsed) in [
    ('installed', 'databaseInstalled', false),
    ('installed and used', 'databaseInstalled', true),
    ('committed', 'committed', false),
    ('committed and used', 'committed', true),
  ]) {
    test('a restore that an older version left $name keeps the rule of the '
        'device, and its chats wait', () async {
      await phone.receiveBackup();
      final device = {_policy: _record(_week)};

      final crash = phone.captureAt('phase=committed');
      await phone.restore();
      await phone.crashBackTo(
        await crash,
        change: () => phone.asOlderVersion(
          rule: device,
          backupRule: {_policy: _record(_quarter)},
          phase: phase,
          databaseUsed: databaseUsed,
        ),
      );

      expect(phone.journal, isNull);
      for (var start = 0; start < 2; start++) {
        expect(await phone.storedRule(), device);
        expect(await phone.startupCleanup(), 0);
        expect(await phone.chats(), ['old backup chat']);
        await phone.restart();
      }
    });
  }

  test('a rule changed after an older version committed its restore '
      'stays', () async {
    await phone.receiveBackup();

    final crash = phone.captureAt('phase=committed');
    await phone.restore();
    await phone.crashBackTo(
      await crash,
      change: () async {
        await phone.asOlderVersion(
          rule: {_policy: _record(_off)},
          backupRule: {_policy: _record(_quarter)},
          phase: 'committed',
        );
        await phone.setStored(_policy, _record(_week));
      },
    );

    expect(await phone.rule(), _sameRule(_week));
    expect(await phone.startupCleanup(), 0);
    expect(await phone.chats(), ['old backup chat']);
  });

  test('a recovery of an older restore that is cut finishes at the next '
      'start', () async {
    await phone.receiveBackup();
    final device = {_policy: _record(_week)};
    final restored = phone.captureAt('phase=committed');
    await phone.restore();
    final cut = expectLater(
      phone.crashBackTo(
        await restored,
        change: () async {
          await phone.asOlderVersion(
            rule: device,
            backupRule: {_policy: _record(_quarter)},
            phase: 'databaseInstalled',
          );
          phone.fixture.failingSecureDelete = _Phone._journalKey;
        },
      ),
      throwsA(anything),
    );
    await cut;
    expect(phone.journal, containsPair('phase', 'committed'));

    phone.fixture.failingSecureDelete = null;
    await phone.restart();

    expect(phone.journal, isNull);
    expect(await phone.storedRule(), device);
    expect(await phone.startupCleanup(), 0);
    expect(await phone.chats(), ['old backup chat']);
  });

  test('a restore without settings that an older version left unfinished '
      'waits as well', () async {
    await phone.receiveBackup();
    await phone.choose(_week);

    final crash = phone.captureAt('phase=committed');
    await phone.restore();
    await phone.crashBackTo(
      await crash,
      change: () => phone.asOlderVersion(phase: 'databaseInstalled'),
    );

    expect(await phone.rule(), _sameRule(_week));
    expect(await phone.startupCleanup(), 0);
    expect(await phone.chats(), ['old backup chat']);
  });

  test('a wait that ended does not start again while the journal of the '
      'restore cannot be deleted', () async {
    await phone.receiveBackup();
    await phone.choose(_week);

    final crash = phone.captureAt('phase=committed');
    await phone.restore();
    await phone.crashBackTo(
      await crash,
      change: () async => AppDatabase.editClosedRestoreCandidate(
        await AppDatabase.getDatabaseFile(identity: _Phone._guest),
        _Phone._guest,
        RestoredChatsHold.remove,
        requireClosedOwner: () {},
      ),
    );

    expect(phone.journal, isNull);
    expect(await phone.restoreRecords(phone.fixture.database), 0);
    expect(await phone.startupCleanup(), 1);
  });

  test(
    'a restore for one owner does not delay the cleanup of another',
    () async {
      await phone.receiveBackup();
      await phone.choose(_week);
      await phone.restore();

      await phone.restart(LocalDataIdentity.authenticated('other-owner'));
      await phone.addChat('old account chat', ageDays: 20);
      await phone.choose(_week);
      expect(await phone.startupCleanup(), 1);
      expect(await phone.chats(), isEmpty);

      await phone.restart();
      expect(await phone.startupCleanup(), 0);
      expect(await phone.chats(), ['old backup chat']);
    },
  );

  for (final record in ['{', 'null', '{"waitedMs":-1,"seenAtMs":0}']) {
    test('an unreadable restore record $record deletes nothing and is '
        'reported', () async {
      await phone.receiveBackup();
      await phone.choose(_week);
      await phone.restore();
      await phone.restart();
      await phone.fixture.database.customUpdate(
        'UPDATE app_data_migrations SET details_json = ? '
        "WHERE migration_key = 'chat_retention_restored_chats_v1'",
        variables: [Variable.withString(record)],
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);

      await expectLater(
        phone.startupCleanup(),
        throwsA(isA<ChatRetentionPolicyUnavailable>()),
      );

      expect(await phone.chats(), ['old backup chat']);
      expect(
        lines.where(
          (line) =>
              line.contains('event=storage.chat_retention.failed') &&
              line.contains('phase=restored_chats_wait') &&
              line.contains('errorRuntimeType='),
        ),
        hasLength(1),
      );
    });
  }
}

const _policy = 'chat_retention_policy';
const _ruleKeys = [
  _policy,
  'chat_retention_enabled',
  'chat_retention_period',
  'chat_retention_exclude_bookmarked',
];
const _weekInOldestFormat = <String, Object>{
  'chat_retention_enabled': true,
  'chat_retention_period': 1,
  'chat_retention_exclude_bookmarked': true,
};

String _record(ChatRetentionSettings rule) => jsonEncode({
  'version': 1,
  'enabled': rule.enabled,
  'periodIndex': rule.period.index,
  'excludeBookmarked': rule.excludeBookmarked,
});

Matcher _sameRule(ChatRetentionSettings rule) => isA<ChatRetentionSettings>()
    .having((value) => value.enabled, 'enabled', rule.enabled)
    .having((value) => value.period, 'period', rule.period)
    .having(
      (value) => value.excludeBookmarked,
      'excludeBookmarked',
      rule.excludeBookmarked,
    );

/// Everything a crash leaves behind.
typedef _DeviceImage = ({
  Map<String, Uint8List> files,
  Map<String, String> secure,
  Map<String, Object> preferences,
});

/// One device with the production restore, recovery and cleanup.
final class _Phone {
  final fixture = BackupRestoreFixture();
  late String _backup;

  static const _guest = LocalDataIdentity.guest();

  Directory get _directory => Directory(p.join(fixture.root.path, 'phone'));

  String get backupPath => _backup;

  /// Makes a backup elsewhere, then starts empty here with only that file.
  /// Older apps also wrote their cleanup rule into it: [oldRule].
  Future<void> receiveBackup({ChatRetentionSettings? oldRule}) async {
    await fixture.destination(
      Directory(p.join(fixture.root.path, 'source')),
      _guest,
    );
    await addChat('old backup chat', ageDays: 20);
    final written = await fixture.backup.createBackup(
      customPath: fixture.root.path,
      options: const BackupOptions(includeApiKeys: false),
    );
    expect(written.success, isTrue, reason: written.error);
    _backup = written.filePath!;
    if (oldRule != null) await _writeRuleIntoBackup(oldRule);
    fixture.secureValues.clear();
    SharedPreferences.setMockInitialValues({});
    await fixture.destination(_directory, _guest, useProductionHooks: true);
    fixture.container.read(databaseProvider);
  }

  Future<void> _writeRuleIntoBackup(ChatRetentionSettings rule) async {
    const name = BackupFileService.preferencesFileName;
    final file = File(_backup);
    final container = BackupEncryptionService();
    final entries = ZipDecoder().decodeBytes(
      await container.extractBackupData(fileData: file.readAsBytesSync()),
    );
    final changed = Archive();
    for (final entry in entries) {
      var content = entry.content as List<int>;
      if (entry.name == name) {
        content = utf8.encode(
          jsonEncode({
            ...jsonDecode(utf8.decode(content)) as Map<String, dynamic>,
            'chat_retention_policy': _record(rule),
            'chat_retention_enabled': rule.enabled,
            'chat_retention_period': rule.period.index,
            'chat_retention_exclude_bookmarked': rule.excludeBookmarked,
          }),
        );
      }
      changed.addFile(
        ArchiveFile.noCompress(entry.name, content.length, content),
      );
    }
    file.writeAsBytesSync(
      container.createUnencryptedBackup(
        archiveData: Uint8List.fromList(ZipEncoder().encode(changed)),
      ),
    );
  }

  Future<void> addChat(String title, {required int ageDays}) async {
    final row = await insertTestConversation(fixture.database, title: title);
    await (fixture.database.update(
      fixture.database.conversations,
    )..where((table) => table.id.equals(row.id))).write(
      ConversationsCompanion(
        createdAt: Value(DateTime.now().subtract(Duration(days: ageDays))),
      ),
    );
  }

  /// What the person does in the settings, also when it changes nothing.
  Future<void> choose(ChatRetentionSettings rule) async {
    final settings = fixture.container.read(
      chatRetentionSettingsProvider.notifier,
    );
    await settings.waitForLoad();
    await settings.setPeriod(rule.period);
    await settings.setExcludeBookmarked(rule.excludeBookmarked);
    await settings.setEnabled(true);
    await settings.setEnabled(rule.enabled);
  }

  Future<void> receiveSynced(ChatRetentionSettings rule) => fixture.container
      .read(chatRetentionSettingsProvider.notifier)
      .fromJson(jsonDecode(_record(rule)) as Map<String, dynamic>);

  Future<int> restoreRecords(AppDatabase database) async =>
      (await database
              .customSelect(
                'SELECT 1 FROM app_data_migrations '
                "WHERE migration_key = 'chat_retention_restored_chats_v1'",
              )
              .get())
          .length;

  Future<ChatRetentionSettings> rule() async =>
      (await fixture.container
              .read(chatRetentionSettingsProvider.notifier)
              .waitForLoad())
          .settings;

  String _key(String key) => localDataPreferenceKey(
    fixture.container.read(localDataIdentityProvider),
    key,
  );

  Future<Object?> stored(String key) async =>
      (await SharedPreferences.getInstance()).get(_key(key));

  Future<void> setStored(String key, String value) async =>
      (await SharedPreferences.getInstance()).setString(_key(key), value);

  Future<List<String>> chats() async => [
    for (final row
        in await fixture.database
            .customSelect(
              'SELECT title FROM conversations WHERE is_deleted = 0',
            )
            .get())
      row.read<String>('title'),
  ];

  Future<int> startupCleanup() => fixture.container
      .read(chatRetentionServiceProvider)
      .executeStartupCleanup();

  Future<void> restore() async {
    final result = await fixture.backup.restoreFromFile(filePath: _backup);
    expect(result.success, isTrue, reason: result.error);
  }

  /// The device as it is when the log first shows [text].
  Future<_DeviceImage> captureAt(String text) {
    final image = Completer<_DeviceImage>();
    unawaited(
      SharedPreferences.getInstance().then((preferences) {
        AppLogger.instance.installSessionSink((line) {
          if (image.isCompleted || !line.contains(text)) return;
          image.complete((
            files: {
              for (final file
                  in _directory.listSync(recursive: true).whereType<File>())
                file.path: file.readAsBytesSync(),
            },
            secure: Map.of(fixture.secureValues),
            preferences: {
              for (final key in preferences.getKeys())
                key: preferences.get(key)!,
            },
          ));
        });
      }),
    );
    return image.future;
  }

  /// Starts the app on that device again, after [change] to it.
  Future<void> crashBackTo(
    _DeviceImage image, {
    Future<void> Function()? change,
  }) async {
    AppLogger.instance.clearSessionSink();
    await _stop();
    _directory.deleteSync(recursive: true);
    for (final MapEntry(:key, :value) in image.files.entries) {
      File(key)
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(value, flush: true);
    }
    fixture.secureValues
      ..clear()
      ..addAll(image.secure);
    SharedPreferences.setMockInitialValues(image.preferences);
    await change?.call();
    await _start(_guest);
  }

  static const _journalKey = 'pending_backup_restore_transaction_v1';

  Map<String, dynamic>? get journal {
    final value = fixture.secureValues[_journalKey];
    return value == null ? null : jsonDecode(value) as Map<String, dynamic>;
  }

  /// Turns the stopped device into what version 1.5.254 leaves at that moment.
  /// It took the rule of the backup, kept both rules in its journal and wrote
  /// no wait. Without [rule] the restore had no settings. A [phase] says that
  /// the restored database is in place, and maybe [databaseUsed] since then.
  Future<void> asOlderVersion({
    Map<String, Object>? rule,
    Map<String, Object> backupRule = const {},
    String? phase,
    bool databaseUsed = false,
  }) async {
    final journal = this.journal!;
    if (phase != null) {
      journal['phase'] = phase;
      final file = await AppDatabase.getDatabaseFile(identity: _guest);
      expect(
        await AppDatabase.editClosedRestoreCandidate(file, _guest, (db) async {
          final written = await restoreRecords(db);
          await RestoredChatsHold.remove(db);
          return written;
        }, requireClosedOwner: () {}),
        1,
      );
      if (!databaseUsed) {
        journal['candidateFingerprint'] =
            '${sha256.convert(file.readAsBytesSync())}';
      }
    }
    final preferences = await SharedPreferences.getInstance();
    for (final key in _ruleKeys) {
      if (rule == null) break;
      final value = backupRule[key];
      (journal['oldPreferences'] as Map<String, dynamic>)[key] = rule[key];
      (journal['newPreferences'] as Map<String, dynamic>)[key] = value;
      await switch (value) {
        final String value => preferences.setString(key, value),
        final bool value => preferences.setBool(key, value),
        final int value => preferences.setInt(key, value),
        _ => preferences.remove(key),
      };
    }
    if (rule == null) {
      journal
        ..['preferencesIncluded'] = false
        ..['oldPreferences'] = <String, Object?>{}
        ..['newPreferences'] = <String, Object?>{};
    }
    fixture.secureValues[_journalKey] = jsonEncode(journal);
  }

  /// The rule on the device, with only the keys that exist.
  Future<Map<String, Object>> storedRule() async {
    final preferences = await SharedPreferences.getInstance();
    return {for (final key in _ruleKeys) key: ?preferences.get(key)};
  }

  /// The app started again: nothing in memory is left of the earlier run.
  Future<void> restart([LocalDataIdentity identity = _guest]) async {
    await _stop();
    await _start(identity);
  }

  Future<void> _stop() async {
    final database = fixture.database;
    final file = await AppDatabase.getDatabaseFile(
      identity: database.localDataIdentity,
    );
    await database.close();
    AppDatabase.clearInProcessInstalledRestoreMarkers([
      p.normalize(file.absolute.path),
    ]);
    await HermesMediaVault.releaseClosedPartition(database.localDataIdentity);
  }

  Future<void> _start(LocalDataIdentity identity) async {
    await fixture.destination(_directory, identity, useProductionHooks: true);
    await fixture.container
        .read(localDataIdentityPersistenceProvider)
        .write(identity);
    await startup.initializeStartupLocalDataIdentity(
      fixture.container,
      allowPersistedFallback: true,
    );
    expect(fixture.container.read(localDataIdentityProvider), identity);
    // Opens the database, as the first screen does.
    fixture.container.read(databaseProvider);
  }
}
