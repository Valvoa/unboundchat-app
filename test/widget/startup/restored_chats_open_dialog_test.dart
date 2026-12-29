// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/retention/chat_retention_provider.dart';
import 'package:unboundchat/services/retention/restored_chats_hold.dart';
import 'package:unboundchat/shared/providers/pending_backup_restore.dart';

import '../../helpers/mock_app_lifecycle_service.dart';
import '../../helpers/recording_partition_hooks.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets('the cleanup that starts while Restore Complete is still open '
      'keeps the restored chats', (tester) async {
    SharedPreferences.setMockInitialValues({
      'app_locale': 'en',
      'onboarding_completed': true,
      'chat_retention_policy': jsonEncode({
        'version': 1,
        'enabled': true,
        'periodIndex': ChatRetentionPeriod.sevenDays.index,
        'excludeBookmarked': true,
      }),
    });
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test.unboundchat',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    final fixture = createTestOverrides();
    final db = fixture.db;
    // A trace stays below the persisted level, so observe the console line.
    final lines = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) lines.add(message);
    };
    final lifecycle = MockAppLifecycleService();
    when(lifecycle.initialize).thenReturn(null);
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, state) =>
              HomeShellGate(location: state.uri, child: const Text('home')),
        ),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...fixture.overrides,
          appLifecycleServiceProvider.overrideWithValue(lifecycle),
          hermesAndroidFcmBridgeProvider.overrideWithValue(null),
          hermesIosApnsBridgeProvider.overrideWithValue(null),
          localDataPartitionHooksProvider.overrideWith(_RuleRebuild.new),
        ],
        child: MaterialApp.router(
          routerConfig: router,
          // The boundary of the app: it replaces the screens while the data
          // is not ready, so they start again afterwards.
          builder: (_, child) => Consumer(
            builder: (_, ref, _) =>
                ref.watch(localDataPartitionControllerProvider).isReady
                ? child ?? const SizedBox.shrink()
                : const LocalDataBoundary(isError: false),
          ),
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
        ),
      ),
    );
    Future<void> settle(Duration total) async {
      const step = Duration(milliseconds: 250);
      for (var passed = Duration.zero; passed < total; passed += step) {
        await tester.pump(step);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
      }
    }

    // The first start runs its own cleanup and finds nothing.
    await settle(const Duration(seconds: 5));
    final container = ProviderScope.containerOf(
      tester.element(find.text('home')),
    );
    final pending = container.read(pendingBackupRestoreProvider.notifier);
    final done = pending.run(() async {
      final result = await container
          .read(localDataPartitionControllerProvider.notifier)
          .replaceActiveDatabase(
            canResumePreviousDatabase: (_) => false,
            install: () => _restore(db),
          );
      return result.success
          ? RestoreResult.success()
          : RestoreResult.failure('refused', BackupErrorType.unknown);
    });
    final original = container.read(pendingBackupRestoreProvider)!;
    await settle(const Duration(milliseconds: 750));
    final restored = await tester.runAsync(() => done);
    expect(restored!.success, isTrue);
    pending.presentationClosed(original);
    // The cleanup starts three seconds after the data is ready again.
    await settle(const Duration(seconds: 8));

    expect(find.text('Restore Complete'), findsOneWidget);
    final chats = await tester.runAsync(
      () => (db.select(
        db.conversations,
      )..where((table) => table.isDeleted.equals(false))).get(),
    );
    expect(chats!.map((chat) => chat.title), ['old', 'fresh']);
    expect(
      lines.where((line) => line.contains('reason=restored_chats_wait')),
      hasLength(1),
      reason: 'The cleanup must really have started and waited.',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await settle(const Duration(seconds: 1));
    router.dispose();
    debugPrint = originalDebugPrint;
  });
}

/// The production hooks rebuild the rule among many other things.
class _RuleRebuild extends RecordingPartitionHooks {
  _RuleRebuild(super.ref);

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async =>
      ref.invalidate(chatRetentionSettingsProvider);
}

/// What a restore leaves: its chats and their record.
Future<void> _restore(AppDatabase db) async {
  // A real file swap lasts longer than a frame, so the screens are replaced.
  await Future<void>.delayed(const Duration(milliseconds: 300));
  final old = await insertTestConversation(db, title: 'old');
  await insertTestConversation(db, title: 'fresh');
  await (db.update(
    db.conversations,
  )..where((table) => table.id.equals(old.id))).write(
    ConversationsCompanion(
      createdAt: Value(DateTime.now().subtract(const Duration(days: 20))),
    ),
  );
  await RestoredChatsHold.begin(db, DateTime.now());
}
