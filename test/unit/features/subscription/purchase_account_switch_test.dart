// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

void main() {
  test('an ownership switch never transports an account API key', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(pendingIdentityActionProvider.notifier);
    final action = PendingIdentityAction(
      kind: PendingIdentityActionKind.linkSubscription,
      requestedFromIdentity: LocalDataIdentity.authenticated('previous'),
      requestedAt: DateTime.now(),
      accountGate: true,
      allowPurchaseAccountSwitch: true,
    );
    notifier.record(action);
    notifier.stageInFlightApiKey(
      expected: action,
      provider: ApiProvider.openRouter,
      key: 'test-only-key',
    );
    expect(
      notifier.takeForResume(
        action: action,
        currentIdentity: LocalDataIdentity.authenticated('owner'),
        authenticatedUserId: 'owner',
        now: DateTime.now(),
      ),
      isNull,
    );
    expect(action.hasInFlightApiKey, false);
  });

  for (final explicitSwitch in [false, true]) {
    for (final kind in [
      PendingIdentityActionKind.linkSubscription,
      PendingIdentityActionKind.purchase,
    ]) {
      test('account switch $explicitSwitch is fenced for ${kind.name}', () {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final notifier = container.read(pendingIdentityActionProvider.notifier);
        final action = PendingIdentityAction(
          kind: kind,
          requestedFromIdentity: LocalDataIdentity.authenticated('previous'),
          requestedAt: DateTime.now(),
          accountGate: true,
          allowPurchaseAccountSwitch: explicitSwitch,
        );
        notifier.record(action);
        final claimed = notifier.takeForResume(
          action: action,
          currentIdentity: LocalDataIdentity.authenticated('owner'),
          authenticatedUserId: 'owner',
          now: DateTime.now(),
        );
        expect(
          claimed != null,
          explicitSwitch && kind == PendingIdentityActionKind.linkSubscription,
        );
      });
    }
  }

  group('recovery credentials are cleared when the action is dropped', () {
    final salt = Uint8List.fromList(List.filled(16, 3));

    PendingIdentityAction guestAction({
      LocalDataIdentity from = const LocalDataIdentity.guest(),
      DateTime? requestedAt,
    }) => PendingIdentityAction(
      kind: PendingIdentityActionKind.enableSync,
      requestedFromIdentity: from,
      requestedAt: requestedAt ?? DateTime.now(),
      anonymousAccountEmail: 'recovered@anon.unboundchat.app',
      anonymousAccountSetupOnly: true,
      anonymousAccountRecovery: true,
    );

    (PendingIdentityActionNotifier, PendingIdentityAction) staged(
      PendingIdentityAction action,
    ) {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(pendingIdentityActionProvider.notifier);
      notifier.record(action);
      expect(
        notifier.stageRecoveryCredentials(
          expected: action,
          password: 'test-only-password',
          salt: salt,
        ),
        isTrue,
      );
      expect(action.hasRecoveryCredentials, isTrue);
      return (notifier, action);
    }

    test('supersede', () {
      final (notifier, action) = staged(guestAction());
      notifier.record(guestAction());
      expect(action.hasRecoveryCredentials, isFalse);
    });

    test('clear', () {
      final (notifier, action) = staged(guestAction());
      notifier.clear(action);
      expect(action.hasRecoveryCredentials, isFalse);
    });

    test('expiry', () {
      final requestedAt = DateTime.now();
      final (notifier, action) = staged(guestAction(requestedAt: requestedAt));
      expect(
        notifier.takeForResume(
          action: action,
          currentIdentity: LocalDataIdentity.authenticated('owner'),
          authenticatedUserId: 'owner',
          now: requestedAt.add(
            PendingIdentityActionNotifier.expiry + const Duration(seconds: 1),
          ),
        ),
        isNull,
      );
      expect(action.hasRecoveryCredentials, isFalse);
    });

    for (final from in [
      const LocalDataIdentity.guest(),
      LocalDataIdentity.authenticated('previous'),
    ]) {
      test('identity mismatch from ${from.kind.name}', () {
        final (notifier, action) = staged(guestAction(from: from));
        expect(
          notifier.takeForResume(
            action: action,
            currentIdentity: LocalDataIdentity.authenticated('owner'),
            authenticatedUserId: 'someone-else',
            now: DateTime.now(),
          ),
          isNull,
        );
        expect(action.hasRecoveryCredentials, isFalse);
      });
    }

    test('a stale expected action is not staged', () {
      final (notifier, stale) = staged(guestAction());
      final current = guestAction();
      notifier.record(current);
      expect(
        notifier.stageRecoveryCredentials(
          expected: stale,
          password: 'test-only-password',
          salt: salt,
        ),
        isFalse,
      );
      expect(stale.hasRecoveryCredentials, isFalse);
      expect(current.hasRecoveryCredentials, isFalse);
    });
  });

  group('recovery hand-off', () {
    final now = DateTime(2026, 7, 29, 12);
    final salt = Uint8List.fromList(List.filled(16, 3));
    late ProviderContainer container;
    late PendingIdentityActionNotifier notifier;

    setUp(() {
      container = ProviderContainer();
      addTearDown(container.dispose);
      notifier = container.read(pendingIdentityActionProvider.notifier);
    });

    PendingIdentityAction? pending() =>
        container.read(pendingIdentityActionProvider);
    PendingIdentityAction? tryWords({
      String email = 'recovered@anon.unboundchat.app',
      Duration later = Duration.zero,
    }) => notifier.stageRecoveryHandoff(
      email: email,
      password: 'test-only-password',
      salt: salt,
      now: now.add(later),
    );
    PendingIdentityAction stage() => tryWords()!;
    PendingIdentityAction recordPurchase({Duration age = Duration.zero}) {
      final action = PendingIdentityAction(
        kind: PendingIdentityActionKind.purchase,
        requestedFromIdentity: const LocalDataIdentity.guest(),
        requestedAt: now.subtract(age),
        packageIdentifier: 'yearly',
      );
      notifier.record(action);
      return action;
    }

    for (final switched in [false, true]) {
      test('closing the app clears staged words (switched: $switched)', () {
        final app = ProviderContainer();
        final action = app
            .read(pendingIdentityActionProvider.notifier)
            .stageRecoveryHandoff(
              email: 'recovered@anon.unboundchat.app',
              password: 'test-only-password',
              salt: salt,
              now: now,
            )!;
        if (switched) {
          app
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated('first'));
        }
        app.dispose();
        expect(action.hasRecoveryCredentials, isFalse);
        expect(pending(), isNull);
      });
    }

    test('stands in for the pending action and gives it back', () {
      final purchase = recordPurchase();
      final staged = stage();
      expect(pending(), same(staged));
      expect(staged.kind, PendingIdentityActionKind.purchase);
      expect(staged.packageIdentifier, 'yearly');
      expect(staged.requestedAt, purchase.requestedAt);
      expect(staged.anonymousAccountSetupOnly, isFalse);
      expect(staged.hasRecoveryCredentials, isTrue);

      notifier.undoRecoveryHandoff(staged);
      expect(pending(), same(purchase));
      expect(staged.hasRecoveryCredentials, isFalse);
    });

    for (final expired in [false, true]) {
      test('only sets up without a usable action, expired=$expired', () {
        if (expired) {
          recordPurchase(
            age:
                PendingIdentityActionNotifier.expiry +
                const Duration(seconds: 1),
          );
        }
        final staged = stage();
        expect(staged.kind, PendingIdentityActionKind.enableSync);
        expect(staged.anonymousAccountSetupOnly, isTrue);
        expect(staged.requestedAt, now);
        expect(staged.hasRecoveryCredentials, isTrue);

        notifier.undoRecoveryHandoff(staged);
        expect(pending(), isNull);
        expect(staged.hasRecoveryCredentials, isFalse);
      });
    }

    test('backing out keeps the key and drops the rest', () {
      final purchase = recordPurchase();
      notifier.stageInFlightApiKey(
        expected: purchase,
        provider: ApiProvider.openRouter,
        key: 'recovery-api-key-fixture',
      );
      final staged = stage();
      expect(staged.inFlightApiKeyProvider, ApiProvider.openRouter);

      notifier.clear(purchase);
      expect(pending(), same(staged));
      expect(staged.continuationCancelled, isTrue);
      expect(staged.hasRecoveryCredentials, isTrue);
      expect(staged.inFlightApiKeyProvider, isNull);

      notifier.undoRecoveryHandoff(staged);
      expect(pending(), isNull);
    });

    for (final withPurchase in [false, true]) {
      test('the same words keep the first try, purchase=$withPurchase', () {
        final purchase = withPurchase ? recordPurchase() : null;
        final first = stage();
        expect(tryWords(email: ' Recovered@anon.unboundchat.app'), isNull);
        expect(pending(), same(first));
        expect(first.hasRecoveryCredentials, isTrue);
        notifier.undoRecoveryHandoff(first);
        expect(pending(), same(purchase));
      });
    }

    test('the same words keep a cancelled first try cancelled', () {
      final purchase = recordPurchase();
      final first = stage();
      notifier.clear(purchase);
      expect(tryWords(), isNull);
      expect(pending(), same(first));
      expect(first.continuationCancelled, isTrue);
      expect(first.hasRecoveryCredentials, isTrue);
    });

    test('the same words replace a first try that can no longer run', () {
      final first = stage();
      first.clearRecoveryCredentials();
      final second = stage();
      expect(pending(), same(second));

      final third = tryWords(
        later:
            PendingIdentityActionNotifier.expiry + const Duration(seconds: 1),
      )!;
      expect(pending(), same(third));
      expect(second.hasRecoveryCredentials, isFalse);
      expect(third.hasRecoveryCredentials, isTrue);
    });

    test('other words stand in for the same action', () {
      final purchase = recordPurchase();
      final first = stage();
      final second = tryWords(email: 'other@anon.unboundchat.app')!;
      expect(first.hasRecoveryCredentials, isFalse);
      notifier.undoRecoveryHandoff(first);
      expect(pending(), same(second));
      expect(second.hasRecoveryCredentials, isTrue);
      notifier.undoRecoveryHandoff(second);
      expect(pending(), same(purchase));
    });

    test('other words do not revive a cancelled action', () {
      final purchase = recordPurchase();
      stage();
      notifier.clear(purchase);
      final second = tryWords(email: 'other@anon.unboundchat.app')!;
      expect(second.anonymousAccountSetupOnly, isTrue);
      notifier.undoRecoveryHandoff(second);
      expect(pending(), isNull);
    });

    test('a cancelled recovery takes no new API key', () {
      final purchase = recordPurchase();
      final staged = stage();
      bool stageKey() => notifier.stageInFlightApiKey(
        expected: staged,
        provider: ApiProvider.openRouter,
        key: 'recovery-api-key-fixture',
      );
      expect(stageKey(), isTrue);

      notifier.clear(purchase);
      expect(stageKey(), isFalse);
      expect(staged.hasInFlightApiKey, isFalse);
      expect(staged.hasRecoveryCredentials, isTrue);
    });

    for (final source in ['expired', 'another account', 'cancelled']) {
      test('a recovery that only sets up takes no API key, $source', () {
        switch (source) {
          case 'expired':
            recordPurchase(
              age:
                  PendingIdentityActionNotifier.expiry +
                  const Duration(seconds: 1),
            );
          case 'another account':
            notifier.record(
              PendingIdentityAction(
                kind: PendingIdentityActionKind.purchase,
                requestedFromIdentity: LocalDataIdentity.authenticated(
                  'previous',
                ),
                requestedAt: now,
              ),
            );
          case 'cancelled':
            final purchase = recordPurchase();
            stage();
            notifier.clear(purchase);
        }
        final staged = tryWords(email: 'other@anon.unboundchat.app')!;
        expect(staged.anonymousAccountSetupOnly, isTrue);
        expect(staged.continuationCancelled, isFalse);
        expect(
          notifier.stageInFlightApiKey(
            expected: staged,
            provider: ApiProvider.openRouter,
            key: 'recovery-api-key-fixture',
          ),
          isFalse,
        );
        expect(staged.hasInFlightApiKey, isFalse);
        expect(staged.hasRecoveryCredentials, isTrue);
      });
    }

    test('an action another account started is not continued', () {
      final link = PendingIdentityAction(
        kind: PendingIdentityActionKind.linkSubscription,
        requestedFromIdentity: LocalDataIdentity.authenticated('previous'),
        requestedAt: now,
        accountGate: true,
        allowPurchaseAccountSwitch: true,
      );
      notifier.record(link);
      final staged = stage();
      expect(staged.kind, PendingIdentityActionKind.enableSync);
      expect(staged.requestedFromIdentity.isGuest, isTrue);
      expect(staged.anonymousAccountSetupOnly, isTrue);
      expect(staged.allowPurchaseAccountSwitch, isFalse);

      notifier.undoRecoveryHandoff(staged);
      expect(pending(), isNull);
      expect(staged.hasRecoveryCredentials, isFalse);
    });

    test('a newer action is not undone', () {
      final staged = stage();
      final newer = recordPurchase();
      expect(staged.hasRecoveryCredentials, isFalse);
      notifier.undoRecoveryHandoff(staged);
      expect(pending(), same(newer));
    });
  });
}
