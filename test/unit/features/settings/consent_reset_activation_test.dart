// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_scheduler.dart';

import '../../../helpers/mock_services.dart';

void main() {
  for (final value in <String?>['false', null, 'true']) {
    for (final failedReads in [0, 1, 2]) {
      for (final failWrite in [false, true]) {
        // Admitted write-fault cases use the real auth preference store.
        if (failWrite && failedReads < 2) continue;
        test(
          'reset preserves consent=$value failedReads=$failedReads failWrite=$failWrite',
          () async {
            var stored = value;
            var reads = 0;
            final mutations = <String>[];
            final storage = MockSecureStorageService();
            when(() => storage.read('sync_enabled')).thenAnswer((_) async {
              if (reads++ < failedReads) throw StateError('private-canary');
              return stored;
            });
            when(() => storage.delete('sync_enabled')).thenAnswer((_) async {
              mutations.add('delete');
              stored = null;
            });
            when(() => storage.write('sync_enabled', any())).thenAnswer((
              call,
            ) async {
              mutations.add('write');
              stored = call.positionalArguments[1] as String;
            });
            final auth = MockSyncAuthService();
            Future<void> enableForReset() => auth.setSyncEnabled(
              true,
              ownRollback: any(named: 'ownRollback'),
            );
            when(enableForReset).thenAnswer((_) async {
              await storage.write('sync_enabled', 'true');
              if (failWrite) throw StateError('private-canary');
            });
            when(
              () => auth.setSyncEnabled(false),
            ).thenAnswer((_) => storage.write('sync_enabled', 'false'));
            when(() => auth.markEncryptionNotReady()).thenReturn(null);
            final sync = MockSyncService();
            when(() => sync.beginLocalAccountReset()).thenAnswer((_) async {});
            when(
              () => sync.subscribeToRealtimeUpdates(),
            ).thenAnswer((_) async => failWrite);
            when(() => sync.unsubscribeFromRealtime()).thenAnswer((_) async {});
            when(
              () => sync.rollbackLocalAccountResetActivation(),
            ).thenAnswer((_) async {});
            final container = ProviderContainer(
              overrides: [
                secureStorageProvider.overrideWithValue(storage),
                syncAuthProvider.overrideWithValue(auth),
                syncServiceProvider.overrideWithValue(sync),
              ],
            );
            addTearDown(container.dispose);
            final logs = <String>[];
            AppLogger.instance.installSessionSink(logs.add);
            addTearDown(AppLogger.instance.clearSessionSink);

            await expectLater(
              container
                  .read(settingsSyncControllerProvider)
                  .completeLocalAccountReset(),
              throwsStateError,
            );
            expect(stored, value);
            expect(reads, failedReads == 0 ? 1 : 2);
            if (failedReads == 2) {
              expect(mutations, isEmpty);
              verifyNever(() => auth.setSyncEnabled(true));
              verifyNever(enableForReset);
              verifyNever(() => sync.subscribeToRealtimeUpdates());
            }
            verifyNever(() => auth.markReady());
            verifyNever(() => sync.completeLocalAccountReset());
            verify(() => sync.rollbackLocalAccountResetActivation()).called(1);
            final failures = logs.where(
              (line) => line.contains('event=sync.cycle.failed'),
            );
            expect(failures, hasLength(failedReads == 1 ? 2 : 1));
            expect(
              failures.every(
                (line) => line.contains('errorCode=operation_invalid_state'),
              ),
              isTrue,
            );
            expect(logs.join(), isNot(contains('private-canary')));
            if (failedReads == 2) {
              // A later user retry must remain diagnosable in the same session.
              when(
                () => storage.read('sync_enabled'),
              ).thenThrow(StateError('private-canary'));
              await expectLater(
                container
                    .read(settingsSyncControllerProvider)
                    .completeLocalAccountReset(),
                throwsStateError,
              );
              expect(mutations, isEmpty);
              expect(stored, value);
              verifyNever(() => auth.setSyncEnabled(true));
              verifyNever(enableForReset);
              verifyNever(() => sync.subscribeToRealtimeUpdates());
              verifyNever(() => auth.markReady());
              verifyNever(() => sync.completeLocalAccountReset());
              verify(
                () => sync.rollbackLocalAccountResetActivation(),
              ).called(1);
              expect(failures, hasLength(2));
              expect(
                failures.last,
                contains('errorCode=operation_invalid_state'),
              );
              expect(logs.join(), isNot(contains('private-canary')));
              when(
                () => storage.read('sync_enabled'),
              ).thenAnswer((_) async => stored);
            }
            if (value == 'false') {
              expect(
                await isDeviceSyncExplicitlyDisabled(
                  () => storage.read('sync_enabled'),
                  'push_only',
                  diagnosticScope: storage,
                ),
                isTrue,
                reason: 'No upload may pass the shared consent admission check',
              );
            }
          },
        );
      }
    }
  }
}
