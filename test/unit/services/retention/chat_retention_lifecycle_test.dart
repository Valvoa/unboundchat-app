// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart'
    show Value, QueryExecutor, QueryInterceptor, ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/retention/chat_retention_provider.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/services/retention/chat_retention_service.dart';
import 'package:unboundchat/services/retention/restored_chats_hold.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'startup cleanup waits for saved policy and preserves protected activity',
    () async {
      SharedPreferences.setMockInitialValues({
        'chat_retention_policy': jsonEncode({
          'version': 1,
          'enabled': true,
          'periodIndex': 1,
          'excludeBookmarked': true,
        }),
        'chat_retention_enabled': true,
        'chat_retention_period': 1,
        'chat_retention_exclude_bookmarked': true,
      });
      final prefs = await SharedPreferences.getInstance();
      final db = createTestDatabase();
      addTearDown(db.close);
      final old = DateTime.now().subtract(const Duration(days: 20));
      final expired = await insertTestConversation(
        db,
        title: 'expired fixture',
      );
      final bookmarked = await insertTestConversation(
        db,
        title: 'bookmarked fixture',
        isBookmarked: true,
      );
      final active = await insertTestConversation(db, title: 'active fixture');
      for (final row in [expired, bookmarked, active]) {
        await (db.update(db.conversations)
              ..where((table) => table.id.equals(row.id)))
            .write(ConversationsCompanion(createdAt: Value(old)));
      }
      await insertTestMessage(db, conversationId: active.id);
      final repository = ConversationRepositoryImpl(db);
      final gate = Completer<SharedPreferences>();
      final container = ProviderContainer(
        overrides: [
          conversationRepositoryProvider.overrideWithValue(repository),
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWithValue(gate.future),
        ],
      );
      addTearDown(container.dispose);
      var settled = false;
      final source = container
          .read(chatRetentionServiceProvider)
          .executeCleanup();
      expect(
        container.read(chatRetentionServiceProvider).executeCleanup(),
        same(source),
      );
      final pending = source.then((count) {
        settled = true;
        return count;
      });
      await Future<void>.delayed(Duration.zero);
      final settledBeforePolicy = settled;
      gate.complete(prefs);
      final deleted = await pending;
      expect(
        settledBeforePolicy,
        isFalse,
        reason: 'Saved enabled retention cannot be skipped during hydration.',
      );
      expect(deleted, 1);
      expect(await repository.getConversation(expired.id), isNull);
      expect(await repository.getConversation(bookmarked.id), isNotNull);
      expect(await repository.getConversation(active.id), isNotNull);
    },
  );
  test(
    'startup cleanup on a Cloud Sync device deletes nothing until a sync succeeds',
    () async {
      final fixture = await _staleChatFixture(cloudSync: true);
      int? deleted;
      final cleanup = fixture.service.executeStartupCleanup().then(
        (count) => deleted = count,
      );
      await Future<void>.delayed(_longerThanACleanup);
      expect(
        deleted,
        isNull,
        reason: 'Local rows may be stale until the first pull.',
      );
      expect(await fixture.staleChat(), isNotNull);
      expect(
        fixture.logs.where(
          (line) =>
              line.contains('event=storage.chat_retention.trace ') &&
              line.contains('reason=awaiting_sync'),
        ),
        hasLength(1),
        reason: fixture.logs.join('\n'),
      );
      fixture.syncHealth.recordSuccess();
      await cleanup.timeout(const Duration(seconds: 5));
      expect(deleted, 1);
      expect(await fixture.staleChat(), isNull);
    },
  );

  test('startup cleanup without Cloud Sync deletes at once', () async {
    final fixture = await _staleChatFixture(cloudSync: false);
    final deleted = await fixture.service.executeStartupCleanup().timeout(
      const Duration(seconds: 5),
    );
    expect(deleted, 1);
    expect(await fixture.staleChat(), isNull);
    expect(
      fixture.logs.where((line) => line.contains('reason=awaiting_sync')),
      isEmpty,
    );
  });

  test(
    'manual cleanup stays immediate while the startup cleanup waits for sync',
    () async {
      final fixture = await _staleChatFixture(cloudSync: true);
      final startup = fixture.service.executeStartupCleanup();
      await Future<void>.delayed(Duration.zero);
      final manual = await fixture.service.executeCleanup().timeout(
        const Duration(seconds: 5),
      );
      expect(manual, 1);
      expect(await fixture.staleChat(), isNull);
      fixture.syncHealth.recordSuccess();
      expect(await startup.timeout(const Duration(seconds: 5)), 0);
    },
  );

  test(
    'startup cleanup ignores a sync that succeeded before it started',
    () async {
      final fixture = await _staleChatFixture(cloudSync: true);
      // For example the previous account of this app session.
      fixture.syncHealth.recordSuccess();
      int? deleted;
      final cleanup = fixture.service.executeStartupCleanup().then(
        (count) => deleted = count,
      );
      await Future<void>.delayed(_longerThanACleanup);
      // A failure republishes the earlier success time.
      fixture.syncHealth.recordFailure();
      await Future<void>.delayed(_longerThanACleanup);
      expect(deleted, isNull);
      expect(await fixture.staleChat(), isNotNull);
      fixture.syncHealth.recordSuccess();
      await cleanup.timeout(const Duration(seconds: 5));
      expect(deleted, 1);
      expect(await fixture.staleChat(), isNull);
    },
  );

  for (final end in ['account switch', 'provider disposal']) {
    test('$end ends the startup wait for sync without deleting', () async {
      final fixture = await _staleChatFixture(cloudSync: true);
      final cleanup = fixture.service.executeStartupCleanup();
      await Future<void>.delayed(_longerThanACleanup);
      final syncHealth = fixture.syncHealth;
      if (end == 'account switch') {
        fixture.container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(LocalDataIdentity.authenticated('other-account'));
      } else {
        fixture.container.dispose();
      }
      expect(await cleanup.timeout(const Duration(seconds: 5)), 0);
      // A later sync belongs to the next account's own startup cleanup.
      syncHealth.recordSuccess();
      await Future<void>.delayed(_longerThanACleanup);
      expect(await fixture.staleChat(), isNotNull);
    });
  }

  test(
    'explicit edit retries a failed preferences hydration without a disabled fallback',
    () async {
      final prefs = _PolicyPreferences();
      var loads = 0;
      final container = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWith((ref) {
            loads++;
            return loads == 1
                ? Future.error(StateError('synthetic preference read refusal'))
                : Future.value(prefs);
          }),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(chatRetentionSettingsProvider.notifier);
      await expectLater(notifier.waitForLoad(), throwsStateError);
      expect(notifier.toJson, throwsA(isA<ChatRetentionPolicyUnavailable>()));
      await notifier.setEnabled(false);
      expect(loads, 2);
      final saved = await notifier.waitForLoad();
      expect(saved.settings.enabled, isFalse);
      expect(saved.settings.excludeBookmarked, isTrue);
    },
  );

  for (final failure in ['false_ack', 'reload']) {
    test(
      'failed $failure remains visible until explicit acknowledged retry',
      () async {
        final failureLogs = captureServiceFailureLogs();

        final prefs = _PolicyPreferences();
        final container = ProviderContainer(
          overrides: [
            localDataSharedPreferencesProvider(
              const LocalDataIdentity.guest(),
            ).overrideWithValue(Future.value(prefs)),
          ],
        );
        addTearDown(container.dispose);
        final notifier = container.read(chatRetentionSettingsProvider.notifier);
        final previous = await notifier.waitForLoad();
        prefs.failure = failure;
        await expectLater(notifier.setEnabled(false), throwsA(anything));
        expect(previous.isCurrent, isFalse);
        await expectLater(notifier.waitForLoad(), throwsA(anything));
        expect(notifier.toJson, throwsA(isA<ChatRetentionPolicyUnavailable>()));
        prefs.failure = null;
        await notifier.setEnabled(false);
        final saved = await notifier.waitForLoad();
        expect(saved.isCurrent, isTrue);
        expect(saved.settings.enabled, isFalse);
        expect(saved.settings.period, ChatRetentionPeriod.sevenDays);
        expect(saved.settings.excludeBookmarked, isTrue);
        expect(jsonDecode(prefs.values['chat_retention_policy']! as String), {
          'version': 1,
          'enabled': false,
          'periodIndex': 1,
          'excludeBookmarked': true,
        });

        await Future<void>.delayed(Duration.zero);
        expectServiceFailureLog(
          failureLogs,
          event: 'storage.policy_mutation.degraded',
          source: 'chat_retention_provider',
        );
      },
    );
  }

  test(
    'obsolete policy rolls back actual SQL before terminal deletion commit',
    () async {
      SharedPreferences.setMockInitialValues({
        'chat_retention_policy': jsonEncode({
          'version': 1,
          'enabled': true,
          'periodIndex': 1,
          'excludeBookmarked': true,
        }),
        'chat_retention_enabled': true,
        'chat_retention_period': 1,
        'chat_retention_exclude_bookmarked': true,
      });
      final prefs = await SharedPreferences.getInstance();
      final interceptor = _HeldDelete();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(interceptor),
      );
      addTearDown(db.close);
      final row = await insertTestConversation(db, title: 'rollback fixture');
      await (db.update(
        db.conversations,
      )..where((t) => t.id.equals(row.id))).write(
        ConversationsCompanion(
          createdAt: Value(DateTime.now().subtract(const Duration(days: 20))),
        ),
      );
      final repository = ConversationRepositoryImpl(db);
      final container = ProviderContainer(
        overrides: [
          conversationRepositoryProvider.overrideWithValue(repository),
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWithValue(Future.value(prefs)),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(chatRetentionSettingsProvider.notifier);
      await notifier.waitForLoad();
      interceptor.armed = true;
      final cleanup = container
          .read(chatRetentionServiceProvider)
          .executeCleanup();
      await interceptor.entered.future.timeout(const Duration(seconds: 2));
      await notifier.setEnabled(false);
      final failure = expectLater(cleanup, throwsStateError);
      interceptor.release.complete();
      await failure;
      expect(await repository.getConversation(row.id), isNotNull);
      expect(prefs.getInt('chat_retention_last_cleanup'), isNull);
    },
  );

  test('a longer period chosen while restored chats are checked stops that '
      'cleanup', () async {
    SharedPreferences.setMockInitialValues({
      'chat_retention_policy': jsonEncode({
        'version': 1,
        'enabled': true,
        'periodIndex': ChatRetentionPeriod.sevenDays.index,
        'excludeBookmarked': true,
      }),
    });
    final prefs = await SharedPreferences.getInstance();
    final interceptor = _HeldCandidates(
      statementParts: const ['FROM "app_data_migrations"'],
    );
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(interceptor),
    );
    addTearDown(db.close);
    final row = await insertTestConversation(db, title: 'restored long ago');
    await (db.update(
      db.conversations,
    )..where((t) => t.id.equals(row.id))).write(
      ConversationsCompanion(
        createdAt: Value(DateTime.now().subtract(const Duration(days: 400))),
      ),
    );
    // Restored eight days ago: enough for seven days, not for ninety.
    await RestoredChatsHold.begin(db, DateTime.now());
    await db
        .update(db.appDataMigrations)
        .write(
          AppDataMigrationsCompanion(
            detailsJson: Value(
              jsonEncode({
                'waitedMs': const Duration(days: 8).inMilliseconds,
                'seenAtMs': DateTime.now().millisecondsSinceEpoch,
              }),
            ),
          ),
        );
    final repository = ConversationRepositoryImpl(db);
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        conversationRepositoryProvider.overrideWithValue(repository),
        isSyncAuthenticatedProvider.overrideWithValue(false),
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(Future.value(prefs)),
      ],
    );
    addTearDown(container.dispose);
    final service = container.read(chatRetentionServiceProvider);
    interceptor.armed = true;
    final refusal = expectLater(
      service.executeStartupCleanup(),
      throwsA(isA<ChatRetentionPolicyUnavailable>()),
    );
    await interceptor.entered.future.timeout(const Duration(seconds: 2));
    await container
        .read(chatRetentionSettingsProvider.notifier)
        .setPeriod(ChatRetentionPeriod.ninetyDays);
    interceptor.release.complete();
    await refusal;

    expect(await service.executeStartupCleanup(), 0);
    expect(await repository.getConversation(row.id), isNotNull);

    await container
        .read(chatRetentionSettingsProvider.notifier)
        .setPeriod(ChatRetentionPeriod.sevenDays);
    expect(await service.executeStartupCleanup(), 1);
    expect(await repository.getConversation(row.id), isNull);
  });

  for (final change in ['policy', 'bookmark', 'activity', 'partition']) {
    test('held real candidate read rechecks $change before deletion', () async {
      SharedPreferences.setMockInitialValues({
        'chat_retention_policy': jsonEncode({
          'version': 1,
          'enabled': true,
          'periodIndex': 1,
          'excludeBookmarked': true,
        }),
        'chat_retention_enabled': true,
        'chat_retention_period': 1,
        'chat_retention_exclude_bookmarked': true,
      });
      final prefs = await SharedPreferences.getInstance();
      final interceptor = _HeldCandidates();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(interceptor),
      );
      addTearDown(db.close);
      final row = await insertTestConversation(db, title: 'held candidate');
      await (db.update(
        db.conversations,
      )..where((t) => t.id.equals(row.id))).write(
        ConversationsCompanion(
          createdAt: Value(DateTime.now().subtract(const Duration(days: 20))),
        ),
      );
      final repository = ConversationRepositoryImpl(db);
      final admission = LocalDataWorkAdmissionBarrier(
        const LocalDataIdentity.guest(),
      );
      final container = ProviderContainer(
        overrides: [
          conversationRepositoryProvider.overrideWithValue(repository),
          localDataWorkAdmissionBarrierProvider.overrideWithValue(admission),
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWithValue(Future.value(prefs)),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(chatRetentionSettingsProvider.notifier);
      final captured = await notifier.waitForLoad();
      interceptor.armed = true;
      final cleanup = container
          .read(chatRetentionServiceProvider)
          .executeCleanup();
      await interceptor.entered.future.timeout(const Duration(seconds: 2));
      Future<void>? closed;
      var closeSettled = false;
      if (change == 'policy') {
        await notifier.setEnabled(false);
      } else if (change == 'bookmark') {
        await repository.toggleBookmark(row.id);
      } else if (change == 'activity') {
        await insertTestMessage(db, conversationId: row.id);
      } else {
        closed = admission.closeAndWait().then((_) => closeSettled = true);
        await Future<void>.delayed(Duration.zero);
        expect(
          closeSettled,
          isFalse,
          reason: 'Erasure must join the registered live database read.',
        );
      }
      final refusal = change == 'policy' || change == 'partition'
          ? expectLater(cleanup, throwsStateError)
          : expectLater(cleanup, completion(0));
      interceptor.release.complete();
      await refusal;
      if (closed != null) {
        await closed;
        admission.open(const LocalDataIdentity.guest());
        expect(
          captured.isCurrent,
          isFalse,
          reason:
              'Same identity reconstruction cannot revive an old generation.',
        );
      }
      expect(await repository.getConversation(row.id), isNotNull);
      expect(prefs.getInt('chat_retention_last_cleanup'), isNull);
    });
  }
}

/// Long enough for an ungated cleanup to finish its real SQL.
const _longerThanACleanup = Duration(milliseconds: 200);

/// One chat whose newest message is older than the enabled 7-day policy, on a
/// device that is signed in to Cloud Sync or not.
Future<
  ({
    ProviderContainer container,
    ChatRetentionService service,
    SyncHealthMonitor syncHealth,
    Future<Object?> Function() staleChat,
    List<String> logs,
  })
>
_staleChatFixture({required bool cloudSync}) async {
  // A trace is below the persisted level, so observe the console line.
  final logs = <String>[];
  final originalDebugPrint = debugPrint;
  debugPrint = (message, {wrapWidth}) {
    if (message != null) logs.add(message);
  };
  addTearDown(() => debugPrint = originalDebugPrint);
  SharedPreferences.setMockInitialValues({
    'chat_retention_policy': jsonEncode({
      'version': 1,
      'enabled': true,
      'periodIndex': 1,
      'excludeBookmarked': true,
    }),
  });
  final prefs = await SharedPreferences.getInstance();
  final db = createTestDatabase();
  addTearDown(db.close);
  final stale = await insertTestConversation(db, title: 'stale fixture');
  final old = DateTime.now().subtract(const Duration(days: 20));
  await (db.update(db.conversations)
        ..where((table) => table.id.equals(stale.id)))
      .write(ConversationsCompanion(createdAt: Value(old)));
  final last = await insertTestMessage(db, conversationId: stale.id);
  await (db.update(db.messages)..where((table) => table.id.equals(last.id)))
      .write(MessagesCompanion(createdAt: Value(old)));
  final repository = ConversationRepositoryImpl(db);
  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(db),
      conversationRepositoryProvider.overrideWithValue(repository),
      isSyncAuthenticatedProvider.overrideWithValue(cloudSync),
      localDataSharedPreferencesProvider(
        const LocalDataIdentity.guest(),
      ).overrideWithValue(Future.value(prefs)),
    ],
  );
  addTearDown(container.dispose);
  return (
    container: container,
    service: container.read(chatRetentionServiceProvider),
    syncHealth: container.read(syncHealthMonitorProvider),
    staleChat: () => repository.getConversation(stale.id),
    logs: logs,
  );
}

class _HeldCandidates extends QueryInterceptor {
  _HeldCandidates({
    this.statementParts = const ['FROM "conversations"', '"is_deleted"'],
  });

  final List<String> statementParts;
  bool armed = false;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runSelect(statement, args);
    if (armed && statementParts.every(statement.contains)) {
      armed = false;
      entered.complete();
      await release.future;
    }
    return result;
  }
}

class _PolicyPreferences implements SharedPreferences {
  final values = <String, Object>{
    'chat_retention_policy': jsonEncode({
      'version': 1,
      'enabled': true,
      'periodIndex': 1,
      'excludeBookmarked': true,
    }),
    'chat_retention_enabled': true,
    'chat_retention_period': 1,
    'chat_retention_exclude_bookmarked': true,
  };
  String? failure;
  @override
  bool? getBool(String key) => values[key] as bool?;
  @override
  int? getInt(String key) => values[key] as int?;
  @override
  String? getString(String key) => values[key] as String?;
  Future<bool> _set(String key, Object value) async {
    if (failure == 'false_ack') return false;
    values[key] = value;
    return true;
  }

  @override
  Future<bool> setBool(String key, bool value) => _set(key, value);
  @override
  Future<bool> setInt(String key, int value) => _set(key, value);
  @override
  Future<bool> setString(String key, String value) => _set(key, value);
  @override
  Future<void> reload() async {
    if (failure == 'reload') {
      throw StateError('synthetic backing reload refusal');
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HeldDelete extends QueryInterceptor {
  bool armed = false;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<int> runDelete(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runDelete(statement, args);
    if (armed && statement.startsWith('DELETE FROM "conversations"')) {
      armed = false;
      entered.complete();
      await release.future;
    }
    return result;
  }
}
