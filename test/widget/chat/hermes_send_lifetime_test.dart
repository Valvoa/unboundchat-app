// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/hermes_send.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';

import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';

final class _HeldRecovery extends Mock implements HermesRecoveryRepository {
  _HeldRecovery(this.repository);
  final DriftHermesMessengerRepository repository;
  final entered = Completer<void>();
  final release = Completer<void>();
  bool hold = true;
  @override
  Future<HermesGatewayRecoverySnapshot?> loadGatewayRecovery(
    String gatewayId,
  ) async {
    if (hold) {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    return repository.loadGatewayRecovery(gatewayId);
  }
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  for (final interruption in [
    'none',
    'cover',
    'cover-return',
    'background-return',
    'account-A-B-A',
  ]) {
    testWidgets('nested stock send retains original lifetime: $interruption', (
      tester,
    ) async {
      final db = createTestDatabase();
      final repository = DriftHermesMessengerRepository(db);
      final fixture = HermesSendFixture();
      final recovery = _HeldRecovery(repository);
      addTearDown(db.close);
      addTearDown(fixture.dispose);
      final chat = await tester.runAsync(() async {
        final result = await repository.bindChannel(
          gatewayId: 'gateway',
          localDeviceId: hermesSendDeviceId,
          channelId: 'channel',
          displayName: 'Stock',
        );
        await adoptHermesRecipient(repository, 'gateway');
        return result;
      });
      late BuildContext sendContext;
      Future<void>? sending;
      var completions = 0;
      final innerNavigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides,
            databaseProvider.overrideWithValue(db),
            hermesMessengerRepositoryProvider.overrideWithValue(repository),
            hermesRecoveryRepositoryProvider.overrideWithValue(recovery),
          ],
          child: Navigator(
            key: innerNavigator,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: Builder(
                  builder: (context) {
                    sendContext = context;
                    return TextButton(
                      onPressed: () {
                        sending = () async {
                          final owner = await admitHermesSend(
                            context,
                            ProviderScope.containerOf(context, listen: false),
                            chat!.conversationId,
                            callerIsCurrent: () => true,
                          );
                          if (owner != null) {
                            await owner.queue(
                              () => repository.queueText(
                                conversationId: chat.conversationId,
                                text: 'held stock send',
                              ),
                            );
                            completions++;
                          }
                        }();
                      },
                      child: const Text('Send'),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send'));
      await settleHermesSend(tester);
      expect(recovery.entered.isCompleted, isTrue);
      if (interruption.startsWith('cover')) {
        unawaited(
          showDialog<void>(
            context: sendContext,
            builder: (_) => const AlertDialog(content: Text('Cover')),
          ),
        );
        await tester.pumpAndSettle();
        if (interruption == 'cover-return') {
          Navigator.of(sendContext, rootNavigator: true).pop();
          await tester.pumpAndSettle();
        }
      } else if (interruption == 'background-return') {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
      } else if (interruption == 'account-A-B-A') {
        final container = ProviderScope.containerOf(sendContext, listen: false);
        final a = container.read(localDataIdentityProvider);
        final notifier = container.read(localDataIdentityProvider.notifier);
        notifier.setForTesting(LocalDataIdentity.authenticated('other'));
        container.read(hermesAccountAuthorityProvider);
        await tester.pump();
        notifier.setForTesting(a);
        container.read(hermesAccountAuthorityProvider);
        await tester.pump();
      }
      recovery.hold = false;
      recovery.release.complete();
      await settleHermesSend(tester);
      await tester.runAsync(() => sending!);
      final rows = await tester.runAsync(() => db.select(db.messages).get());
      expect(completions, interruption == 'none' ? 1 : 0);
      expect(rows, hasLength(interruption == 'none' ? 1 : 0));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }
}
