// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/local_data/local_data_set_aside.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/recovery_phrase_entry_screen.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/anon_auth/anon_credential_service.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/pending_identity_action_resumer.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_settings_sync_controller.dart';
import '../../helpers/recording_browser_profile_engine.dart';
import '../../helpers/reminder_tasks_repository.dart';
import '../../helpers/test_data_builders.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

class _Client extends Mock implements SupabaseClient {}

class _Auth extends Mock implements GoTrueClient {}

enum _Case {
  returnedKey,
  temporaryRefusal,
  refusedRecheck,
  staleConfirmation,
  locked,
  lockedControls,
  beforePlan,
  beforeMove,
  staleFollower,
  pendingReturned,
  pendingRefused,
  interrupted,
  confirmed,
  words,
  wordsCancelled,
  wordsExpired,
  wordsSwitched,
  wordsWithPeer,
}

void main() {
  for (final scenario in _Case.values) {
    testWidgets('sign-in with unavailable device keys: ${scenario.name}', (
      tester,
    ) async {
      PackageInfo.setMockInitialValues(
        appName: 'UnboundChat',
        packageName: 'test.unboundchat',
        version: '1',
        buildNumber: '1',
        buildSignature: '',
      );
      final root = await tester.runAsync(
        () => Directory.systemTemp.createTemp('sign-in-recovery-'),
      );
      final oldPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root!.path);
      AppDirectories.clearCache();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final account = LocalDataIdentity.authenticated('first');
      final other = LocalDataIdentity.authenticated('second');
      SharedPreferences.setMockInitialValues({
        localDataSyncConfirmationPreferenceKey(account): true,
      });
      final client = _Client();
      final auth = _Auth();
      when(() => client.auth).thenReturn(auth);
      final user = User(
        id: account.userId!,
        appMetadata: {},
        userMetadata: {},
        aud: 'authenticated',
        createdAt: '2026-10-29T00:00:00Z',
      );
      when(() => auth.currentUser).thenReturn(user);
      final secure = <String, String>{};
      final accountSlot = SecureDatabaseEncryptionKeyStore()
          .physicalKeyForTesting(account);
      var refuse = false;
      late String saved;
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        final key = args['key'] as String;
        switch (call.method) {
          case 'read':
            if (refuse && key == accountSlot) {
              throw PlatformException(code: 'temporarily_unavailable');
            }
            return secure[key];
          case 'write':
            secure[key] = args['value'] as String;
            return null;
          case 'delete':
            secure.remove(key);
            return null;
          default:
            throw StateError('unexpected secure storage call');
        }
      });
      var locked = false;
      final words = {
        _Case.words,
        _Case.wordsCancelled,
        _Case.wordsExpired,
        _Case.wordsSwitched,
        _Case.wordsWithPeer,
      }.contains(scenario);
      final settings = MockSettingsSyncController();
      var starts = 0;
      var elapsed = Duration.zero;
      late final SyncAuthService service;
      final container = ProviderContainer(
        overrides: [
          if (words) ...[
            pendingIdentityActionClockProvider.overrideWithValue(
              () => DateTime.now().add(elapsed),
            ),
            syncAuthProvider.overrideWith((_) => service),
            currentUserProvider.overrideWith((_) => service.currentUser),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            settingsSyncControllerProvider.overrideWithValue(settings),
            syncUnlockControllerProvider.overrideWith(
              (_) => SyncUnlockController(
                settings,
                startBackgroundSync: () => starts++,
              ),
            ),
          ],
          isAppLockedProvider.overrideWith((_) => locked),
          supabaseClientProvider.overrideWithValue(client),
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataPartitionHooksProvider.overrideWith(
            RiverpodLocalDataPartitionHooks.new,
          ),
          tasksRepositoryProvider.overrideWithValue(ReminderTasksRepository()),
        ],
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          container.dispose();
          messenger.setMockMethodCallHandler(channel, null);
          AppLogger.instance.clearSessionSink();
          AppDirectories.clearCache();
          PathProviderPlatform.instance = oldPaths;
          await root.delete(recursive: true);
        });
      });
      final files = <LocalDataIdentity, File>{};
      final original = <LocalDataIdentity, List<int>>{};
      const guest = LocalDataIdentity.guest();
      final backups = BackupFileService(identity: account);
      late File beforeSignIn;
      var signInCurrent = true;
      await tester.runAsync(() async {
        // Guest has already started fresh. Both old account files still exist.
        for (final identity in [account, other, guest]) {
          final db = AppDatabase(identity: identity);
          await insertTestConversation(db, title: 'sentinel');
          await db.close();
          final file = await AppDatabase.getDatabaseFile(identity: identity);
          files[identity] = file;
          original[identity] = await file.readAsBytes();
        }
        if (scenario == _Case.confirmed) {
          beforeSignIn = await backups.saveBackupFile(
            Uint8List(1),
            'before.unboundbackup',
          );
          await beforeSignIn.setLastModified(DateTime.utc(2025));
        }
        saved = secure[accountSlot]!;
        refuse = scenario == _Case.temporaryRefusal;
        for (final identity in [account, other]) {
          secure.remove(
            SecureDatabaseEncryptionKeyStore().physicalKeyForTesting(identity),
          );
        }
        if (words) return;
        expect(
          await activateAuthLocalDataIdentity(
            container.read,
            account.userId,
            isCurrent: () => signInCurrent,
          ),
          isFalse,
        );
      });
      if (words) {
        // Public zero-entropy BIP39 vector.
        final phrase = [...List.filled(11, 'abandon'), 'about'].join(' ');
        final credentials = await tester.runAsync(
          () => AnonCredentialService().deriveCredentials(phrase),
        );
        final server = FakeSyncServer.entitled();
        final device = server.newClient(userId: account.userId!);
        final writer = scenario == _Case.wordsWithPeer
            ? server.newClient(userId: account.userId!)
            : device;
        await writer.writeProfile({'salt': credentials!.encryptionSalt});
        when(
          settings.getCloudAccountState,
        ).thenAnswer((_) async => SyncCloudAccountState.current);
        when(settings.getStoredSalt).thenAnswer(
          (_) async => (await device.readProfile())!['salt'] as Uint8List,
        );
        when(settings.isLockedOut).thenAnswer((_) async => false);
        when(
          () => settings.stageEncryptionCandidate(
            credentials.password,
            credentials.encryptionSalt,
          ),
        ).thenAnswer((_) async {});
        when(settings.verifyPassphrase).thenAnswer((_) async => true);
        when(settings.persistVerifiedEncryptionKeys).thenAnswer((_) async {});
        when(settings.resetFailedDecryptionAttempts).thenAnswer((_) async {});
        when(() => settings.setSyncEnabled(true)).thenAnswer((_) async {});
        when(settings.markReady).thenReturn(null);
        when(settings.pullApiKeysAndInvalidate).thenAnswer((_) async => true);
        when(settings.subscribeToRealtimeUpdates).thenAnswer((_) async => true);
        final backend = FakeSupabaseAdapter(
          device,
          userEmail: credentials.email,
        );
        when(
          () => auth.currentUser,
        ).thenAnswer((_) => backend.auth.currentUser);
        service = SyncAuthService(
          supabaseClient: backend,
          activateLocalDataIdentityWithAuthority: (id, {required isCurrent}) =>
              activateAuthLocalDataIdentity(
                container.read,
                id,
                isCurrent: isCurrent,
              ),
        );
        addTearDown(service.dispose);
        messenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async =>
              call.method == 'Clipboard.getData' ? {'text': phrase} : null,
        );
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: UncontrolledProviderScope(
              container: container,
              child: const RecoveryPhraseEntryScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Paste Phrase'));
        await tester.pumpAndSettle();
        final button = find.widgetWithText(CtaButton, 'Recover Account');
        await tester.ensureVisible(button);
        await tester.runAsync(() => tester.tap(button));
        final clock = Stopwatch()..start();
        var retired = false;
        while (!container
                .read(localDataPartitionControllerProvider)
                .canStartFresh &&
            clock.elapsed < const Duration(seconds: 20)) {
          if (!retired &&
              container.read(localDataPartitionAccessProvider) !=
                  LocalDataPartitionAccess.ready) {
            await tester.pumpWidget(const SizedBox.shrink());
            retired = true;
          }
          await tester.pump(const Duration(milliseconds: 10));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
      }
      signInCurrent = false;
      final partition = localDataPartitionControllerProvider;
      final controller = container.read(partition.notifier);
      final failure = container.read(partition);
      final reason = refuse ? 'key_store_unreadable' : 'missing_key';
      expect(container.read(partition).activeIdentity, account);
      expect(
        logs.any(
          (line) =>
              line.contains('step=rebuild') && line.contains('reason=$reason'),
        ),
        isTrue,
      );
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Consumer(
              builder: (_, ref, _) {
                final state = ref.watch(partition);
                return state.isReady
                    ? const Text('ready')
                    : LocalDataBoundary(
                        isError: state.status == LocalDataPartitionStatus.error,
                      );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final archive = Directory('${files[account]!.parent.path}/set-aside');
      if (scenario == _Case.temporaryRefusal) {
        expect(find.byKey(const ValueKey('startup_fresh')), findsNothing);
        expect(failure.canStartFresh, isFalse);
      } else {
        expect(find.text("Can't open your data"), findsOneWidget);
      }
      expect(
        logs.any(
          (line) =>
              line.contains('event=ui.startup_database.failed') &&
              line.contains('partitionKind=account') &&
              line.contains('reason=$reason'),
        ),
        isTrue,
      );
      if (scenario == _Case.lockedControls) {
        locked = true;
        container.invalidate(isAppLockedProvider);
        await tester.pump();
        expect(
          find.byKey(const ValueKey('startup_retry')).hitTestable(),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('startup_fresh')).hitTestable(),
          findsNothing,
        );
        locked = false;
        container.invalidate(isAppLockedProvider);
        await tester.pump();
        expect(find.byKey(const ValueKey('startup_retry')), findsOneWidget);
      }
      if (const {
        _Case.interrupted,
        _Case.pendingReturned,
        _Case.pendingRefused,
        _Case.staleFollower,
      }.contains(scenario)) {
        await tester.runAsync(() async {
          final file = files[account]!;
          await container
              .read(localDataPartitionHooksProvider)
              .closeDatabaseIfActive();
          // The person had confirmed. The previous attempt stopped after
          // publishing its plan, before moving the database.
          await expectLater(
            LocalDataSetAside(
              afterStep: (step) async {
                if (step == 'plan_published') throw StateError('interrupted');
              },
            ).run(
              database: file,
              identity: account,
              reason: 'missing_key',
              appVersion: '1',
            ),
            throwsStateError,
          );
          expect(await LocalDataSetAside.hasPending(file), isTrue);
          if (scenario == _Case.pendingReturned) secure[accountSlot] = saved;
          if (scenario == _Case.pendingRefused) refuse = true;
          if (scenario == _Case.staleFollower) {
            when(() => auth.currentUser).thenReturn(null);
            expect((await controller.switchTo(account)).isReady, isFalse);
            when(() => auth.currentUser).thenReturn(user);
          } else {
            expect(await controller.retryFailedOperation(), isTrue);
          }
          expect(await LocalDataSetAside.hasPending(file), isFalse);
          if (scenario != _Case.pendingReturned) {
            expect(await file.readAsBytes(), original[account]);
            expect(container.read(partition).isReady, isFalse);
            if (scenario == _Case.interrupted) {
              expect(container.read(partition).canStartFresh, isTrue);
              return;
            }
            refuse = false;
            secure[accountSlot] = saved;
            expect(await controller.retryFailedOperation(), isTrue);
          }
          expect(container.read(partition).isReady, isTrue);
          final db = container.read(databaseProvider);
          expect(
            (await db.select(db.conversations).get()).single.title,
            'sentinel',
          );
          await db.close();
        });
        await tester.pumpAndSettle();
        if (scenario != _Case.interrupted) return;
      } else if (!words && scenario != _Case.confirmed) {
        await tester.runAsync(() async {
          Future<void> unchanged() async {
            expect(await archive.exists(), isFalse);
            expect(await files[account]!.readAsBytes(), original[account]);
          }

          switch (scenario) {
            case _Case.lockedControls:
            case _Case.locked:
              locked = true;
              container.invalidate(isAppLockedProvider);
              expect(await controller.startFreshForAccount(failure), isFalse);
              expect(await controller.retryFailedOperation(), isFalse);
              await unchanged();
              locked = false;
              container.invalidate(isAppLockedProvider);
            case _Case.beforePlan:
            case _Case.beforeMove:
              // Expire the live SDK session while the real plan is written
              // or its first destination is being prepared.
              final file = files[account]!;
              final native = Zone.current;
              var changed = false;
              final result = await IOOverrides.runZoned(
                () => controller.startFreshForAccount(failure),
                createFile: (path) {
                  if (scenario == _Case.beforePlan
                      ? path.startsWith('${file.path}.set-aside.json.')
                      : path.startsWith('${archive.path}/') &&
                            path.endsWith(file.uri.pathSegments.last)) {
                    changed = true;
                    when(() => auth.currentUser).thenReturn(null);
                  }
                  return native.run(() => File(path));
                },
              );
              expect(changed, isTrue);
              expect(result, isFalse);
              expect(await file.readAsBytes(), original[account]);
              expect(
                await LocalDataSetAside.hasPending(file),
                scenario == _Case.beforeMove,
              );
              when(() => auth.currentUser).thenReturn(user);
              secure[accountSlot] = saved;
              expect((await controller.switchTo(account)).isReady, isTrue);
              await container.read(databaseProvider).close();
              return;
            case _Case.staleConfirmation:
              when(() => auth.currentUser).thenReturn(null);
              expect(await controller.startFreshForAccount(failure), isFalse);
              when(() => auth.currentUser).thenReturn(user);
              expect(await controller.retryFailedOperation(), isTrue);
              expect(container.read(partition).canStartFresh, isTrue);
              expect(await controller.startFreshForAccount(failure), isFalse);
              await unchanged();
            case _Case.refusedRecheck:
              refuse = true;
              expect(await controller.startFreshForAccount(failure), isFalse);
              expect(container.read(partition).canStartFresh, isFalse);
              expect(
                logs.any(
                  (line) =>
                      line.contains('step=recover_closed_account') &&
                      line.contains('reason=key_store_unreadable'),
                ),
                isTrue,
              );
              await unchanged();
            case _Case.temporaryRefusal:
              expect(await controller.startFreshForAccount(failure), isFalse);
              await unchanged();
            case _Case.returnedKey:
              await unchanged();
            case _Case.staleFollower:
            case _Case.pendingReturned:
            case _Case.pendingRefused:
            case _Case.interrupted:
            case _Case.wordsSwitched:
            case _Case.wordsExpired:
            case _Case.wordsCancelled:
            case _Case.wordsWithPeer:
            case _Case.words:
            case _Case.confirmed:
              throw StateError('Expected confirmed recovery');
          }
          refuse = false;
          secure[accountSlot] = saved;
          if (scenario == _Case.returnedKey) {
            expect(await controller.startFreshForAccount(failure), isTrue);
          } else {
            expect(await controller.retryFailedOperation(), isTrue);
          }
          expect(container.read(partition).isReady, isTrue);
          expect(await archive.exists(), isFalse);
          final db = container.read(databaseProvider);
          expect(
            (await db.select(db.conversations).get()).single.title,
            'sentinel',
          );
          await db.close();
        });
        await tester.pumpAndSettle();
        return;
      }

      if (words ||
          scenario == _Case.confirmed ||
          scenario == _Case.interrupted) {
        Future<void> dialog() async {
          // The confirmation starts real file I/O and a Drift isolate. Keep
          // their continuations outside the widget binding's simulated clock.
          await tester.runAsync(
            () => tester.tap(find.byKey(const ValueKey('startup_fresh'))),
          );
          await tester.pumpAndSettle();
          expect(
            find.textContaining("this account's local data"),
            findsOneWidget,
          );
          expect(
            find.text('Chats synced to your account, downloaded again'),
            findsOneWidget,
          );
        }

        if (scenario == _Case.wordsSwitched) {
          final action = container.read(pendingIdentityActionProvider)!;
          final identity = container.read(localDataIdentityProvider.notifier);
          identity.setForTesting(other);
          identity.setForTesting(account);
          expect(action.hasRecoveryCredentials, isFalse);
          expect(container.read(pendingIdentityActionProvider), isNull);
        }
        await dialog();
        if (!words || scenario == _Case.wordsCancelled) {
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          await tester.runAsync(() async {
            expect(await files[account]!.readAsBytes(), original[account]);
          });
          if (words) {
            elapsed = const Duration(minutes: 1);
            expect(
              container
                  .read(pendingIdentityActionProvider)
                  ?.hasRecoveryCredentials,
              isTrue,
            );
            verifyNever(settings.verifyPassphrase);
          }
          await dialog();
        }
        await tester.runAsync(() => tester.tap(find.text('Start fresh')));
        final clock = Stopwatch()..start();
        while (!container.read(partition).isReady &&
            clock.elapsed < const Duration(seconds: 20)) {
          await tester.pump(const Duration(milliseconds: 10));
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        }
      }
      expect(container.read(partition).isReady, isTrue);
      await tester.pumpAndSettle();
      expect(find.text('ready'), findsOneWidget);
      if (words && scenario != _Case.wordsSwitched) {
        if (scenario == _Case.wordsExpired) {
          elapsed =
              PendingIdentityActionNotifier.expiry + const Duration(seconds: 1);
        }
        final action = container.read(pendingIdentityActionProvider);
        expect(action?.hasRecoveryCredentials, isTrue);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: PendingIdentityActionResumer(
                child: Builder(
                  builder: (context) {
                    GuestChoiceScope.report(context, (
                      identity: account,
                      failed: false,
                    ));
                    return const Text('ready');
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (scenario == _Case.wordsExpired) {
          expect(starts, 0);
          verifyNever(settings.verifyPassphrase);
          verifyNever(settings.persistVerifiedEncryptionKeys);
        } else {
          expect(starts, 1);
          verify(settings.verifyPassphrase).called(1);
          verify(settings.persistVerifiedEncryptionKeys).called(1);
          verify(settings.pullApiKeysAndInvalidate).called(1);
          expect(
            logs.where((line) => line.contains('recovery_key_installed')),
            hasLength(1),
          );
        }
        expect(action!.hasRecoveryCredentials, isFalse);
        expect(container.read(pendingIdentityActionProvider), isNull);
      }
      expect(container.read(partition).activeIdentity, account);
      final uploads = container.read(localDataSyncConfirmationProvider);
      expect(uploads.identity, account);
      expect(uploads.isRequired, isTrue);
      expect(controller.finishedIdentityTransitions, 1);
      await tester.runAsync(() async {
        final db = container.read(databaseProvider);
        expect(db.localDataIdentity, account);
        expect(await db.select(db.conversations).get(), isEmpty);
        await db.close();
        for (final identity in [guest, other]) {
          expect(await files[identity]!.readAsBytes(), original[identity]);
        }
        final folder = await archive
            .list()
            .where((entry) => File('${entry.path}/receipt.json').existsSync())
            .single;
        final name = files[account]!.uri.pathSegments.last;
        expect(
          await File('${folder.path}/$name').readAsBytes(),
          original[account],
        );
        expect(await File('${folder.path}/receipt.json').exists(), isTrue);
        if (scenario == _Case.confirmed) {
          await backups.cleanupOldBackups(0);
          expect(await beforeSignIn.exists(), isTrue);
        }
      });
    });
  }
}
