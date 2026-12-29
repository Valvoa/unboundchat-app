// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/settings/data/providers/password_recovery_provider.dart';
import 'package:unboundchat/services/deep_link/deep_link_service.dart';
import 'package:unboundchat/services/deep_link/owned_auth_callbacks.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

import '../../../../../helpers/password_recovery_sdk_fixture.dart';

class _Identity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() => LocalDataIdentity.authenticated('candidate');
}

class _Partition extends LocalDataPartitionController {
  @override
  LocalDataPartitionState build() => LocalDataPartitionState.ready(
    LocalDataIdentity.authenticated('candidate'),
  );
}

class _Unlocked extends AppLockService {
  @override
  AppLockState build() => const AppLockState(isLocked: false, isResolved: true);
  void cover() => state = state.copyWith(isLocked: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<({RecoverySdkFixture sdk, ProviderContainer container})>
  ready() async {
    final sdk = RecoverySdkFixture();
    await sdk.initialize();
    await sdk.ready();
    // The app rebuilds syncAuthProvider when the captured partition changes.
    // Retire the origin facade after its actual cutover has joined, then bind
    // the candidate facade before capturing any recovery form operations.
    await sdk.service.dispose();
    sdk.service = sdk.buildService();
    final links = DeepLinkService()..configureAuthCallbacks(sdk.callbacks);
    final container = ProviderContainer(
      overrides: [
        syncAuthProvider.overrideWithValue(sdk.service),
        deepLinkServiceProvider.overrideWithValue(links),
        localDataIdentityProvider.overrideWith(_Identity.new),
        localDataPartitionControllerProvider.overrideWith(_Partition.new),
        appLockServiceProvider.overrideWith(_Unlocked.new),
      ],
    );
    container.listen(passwordRecoveryAuthorityProvider, (_, _) {});
    addTearDown(() async {
      container.dispose();
      await sdk.close();
    });
    return (sdk: sdk, container: container);
  }

  test(
    'ready Close enters actual service lease and joins exact journal deletion',
    () async {
      final fixture = await ready();
      final form = fixture.container.read(passwordRecoveryAuthorityProvider)!;
      expect(form.isCurrent, isTrue);
      final entered = Completer<void>();
      final release = Completer<void>();
      fixture.sdk.secrets.beforeDelete = (key) async {
        if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        }
      };
      final dismissed = form.dismiss();
      Future<void>? closing;
      try {
        await entered.future;
        var settled = false;
        unawaited(dismissed.then((_) => settled = true));
        await Future<void>.delayed(Duration.zero);
        expect(settled, isFalse);
        var closed = false;
        closing = form.close().then((_) => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(fixture.sdk.departures.tryBeginAccountReplacement(), isNull);
        expect(fixture.sdk.passwordUpdates, 0);
      } finally {
        release.complete();
      }
      expect(await dismissed, isTrue);
      await closing;
      expect(await fixture.sdk.storage.readCallbackIntent(), isNull);
      expect(fixture.sdk.callbacks.recoveryState, OwnedAuthRecoveryState.none);
      expect(form.isCurrent, isFalse);
      await form.close();
    },
  );

  test(
    'retired form Close cannot withdraw a newer exact recovery journal',
    () async {
      final fixture = await ready();
      final old = fixture.container.read(passwordRecoveryAuthorityProvider)!;
      final before = await fixture.sdk.storage.readCallbackIntent();
      final dismissal = fixture.sdk.service.capturePasswordRecoveryDismissal();
      expect(dismissal, isNotNull);
      expect(
        await fixture.sdk.service.dismissPasswordRecovery(dismissal!),
        isTrue,
      );
      await fixture.sdk.ready();
      fixture.container.invalidate(passwordRecoveryAuthorityProvider);
      final next = await fixture.sdk.storage.readCallbackIntent();
      // Join actual storage and provider revisions before capturing the current
      // form; an adapter captured during that rebuild is correctly retired.
      await fixture.container.pump();
      final current = fixture.container.read(
        passwordRecoveryAuthorityProvider,
      )!;
      expect(next?.instance, isNot(before?.instance));
      expect(current.isCurrent, isTrue);
      expect(await old.dismiss(), isFalse);
      expect(
        (await fixture.sdk.storage.readCallbackIntent())?.instance,
        next?.instance,
      );
      expect(fixture.sdk.callbacks.recoveryState, OwnedAuthRecoveryState.ready);
      expect(fixture.sdk.passwordUpdates, 0);
      await old.close();
    },
  );

  test(
    'lock fences adapter but actual admitted PUT and close remain joined',
    () async {
      final fixture = await ready();
      final form = fixture.container.read(passwordRecoveryAuthorityProvider)!;
      final release = Completer<void>();
      fixture.sdk.updateRelease = release.future;
      final submitted = form.submit('fixture-password');
      await fixture.sdk.updateEntered.future;
      (fixture.container.read(appLockServiceProvider.notifier) as _Unlocked)
          .cover();
      expect(fixture.container.read(passwordRecoveryAuthorityProvider), isNull);
      var closed = false;
      final closing = form.close().then((_) => closed = true);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(form.isCurrent, isFalse);
        expect(
          await form.submit('fixture-repeat'),
          PasswordRecoveryResult.unavailable,
        );
        expect(await form.dismiss(), isFalse);
        expect(fixture.sdk.departures.tryBeginAccountReplacement(), isNull);
        expect(fixture.sdk.passwordUpdates, 1);
      } finally {
        release.complete();
      }
      await submitted;
      await closing;
      expect(closed, isTrue);
      expect(fixture.sdk.passwordUpdates, 1);
    },
  );

  test(
    'authority-null unavailable Close refuses held PUT and retains unknown claimed debt',
    () async {
      final fixture = await ready();
      final form = fixture.container.read(passwordRecoveryAuthorityProvider)!;
      final release = Completer<void>();
      fixture.sdk.updateRelease = release.future;
      final submitted = form.submit('fixture-password');
      await fixture.sdk.updateEntered.future;
      await fixture.sdk.replaceWithForeignSession();
      await Future<void>.delayed(Duration.zero);
      fixture.container.invalidate(passwordRecoveryAuthorityProvider);
      final unavailable = fixture.container.read(
        passwordRecoveryAuthorityProvider,
      );
      try {
        expect(unavailable, isNotNull);
        expect(unavailable!.isCurrent, isFalse);
        expect(await unavailable.dismiss(), isFalse);
        expect(
          await unavailable.submit('fixture-repeat'),
          PasswordRecoveryResult.unavailable,
        );
        expect(
          (await fixture.sdk.storage.readCallbackIntent())?.phase,
          AuthCallbackPhase.claimed,
        );
        expect(fixture.sdk.departures.tryBeginAccountReplacement(), isNull);
        expect(fixture.sdk.passwordUpdates, 1);
      } finally {
        release.complete();
      }
      expect(await submitted, PasswordRecoveryResult.unavailable);
      expect(await unavailable.dismiss(), isFalse);
      expect(
        (await fixture.sdk.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      expect(
        fixture.sdk.callbacks.recoveryState,
        OwnedAuthRecoveryState.unavailable,
      );
      expect(fixture.sdk.passwordUpdates, 1);
      await form.close();
      await unavailable.close();
    },
  );

  for (final (code, expected) in [
    ('same_password', PasswordRecoveryResult.samePassword),
    ('weak_password', PasswordRecoveryResult.failed),
  ]) {
    test(
      'provider $code refusal keeps the form open for another password',
      () async {
        final fixture = await ready();
        final container = fixture.container;
        container.listen(passwordRecoveryControllerProvider, (_, _) {});
        // The app delivers the first recovery and auth states long before Save.
        await container.read(passwordRecoveryEventsProvider.future);
        await container.read(syncAuthStateProvider.future);
        await container.pump();
        final controller = container.read(
          passwordRecoveryControllerProvider.notifier,
        );
        expect(
          container.read(passwordRecoveryControllerProvider).available,
          isTrue,
        );
        fixture.sdk.updateResponse = () =>
            http.Response(jsonEncode({'error_code': code}), 422);
        final outcome = await controller.submit('fixture-password');
        await container.pump();
        expect(fixture.sdk.passwordUpdates, 1);
        expect(
          fixture.sdk.callbacks.recoveryState,
          OwnedAuthRecoveryState.ready,
        );
        expect(outcome, expected);
        final state = container.read(passwordRecoveryControllerProvider);
        expect(state.available, isTrue);
        expect(state.busy, isFalse);
        expect(state.result, expected);
        fixture.sdk.updateResponse = null;
        expect(
          await controller.submit('fixture-other-password'),
          PasswordRecoveryResult.success,
        );
        expect(fixture.sdk.passwordUpdates, 2);
      },
    );
  }

  test('a rebuild during a refused Save still reopens the form', () async {
    final fixture = await ready();
    final container = fixture.container;
    container.listen(passwordRecoveryControllerProvider, (_, _) {});
    await container.read(passwordRecoveryEventsProvider.future);
    await container.read(syncAuthStateProvider.future);
    await container.pump();
    final controller = container.read(
      passwordRecoveryControllerProvider.notifier,
    );
    final release = Completer<void>();
    fixture.sdk.updateRelease = release.future;
    fixture.sdk.updateResponse = () =>
        http.Response(jsonEncode({'error_code': 'same_password'}), 422);
    final submitted = controller.submit('fixture-password');
    await fixture.sdk.updateEntered.future;
    // A provider rebuild while the PUT runs captures no password authority.
    container.invalidate(passwordRecoveryAuthorityProvider);
    await container.pump();
    expect(container.read(passwordRecoveryControllerProvider).available, false);
    release.complete();
    await submitted;
    await container.pump();
    expect(fixture.sdk.callbacks.recoveryState, OwnedAuthRecoveryState.ready);
    expect(container.read(passwordRecoveryControllerProvider).available, true);
    fixture.sdk.updateResponse = null;
    expect(
      await controller.submit('fixture-other-password'),
      PasswordRecoveryResult.success,
    );
    expect(fixture.sdk.passwordUpdates, 2);
  });

  test('a rebuild during a failed Save keeps the used link closed', () async {
    final fixture = await ready();
    final container = fixture.container;
    container.listen(passwordRecoveryControllerProvider, (_, _) {});
    await container.read(passwordRecoveryEventsProvider.future);
    await container.read(syncAuthStateProvider.future);
    await container.pump();
    final controller = container.read(
      passwordRecoveryControllerProvider.notifier,
    );
    final release = Completer<void>();
    fixture.sdk.updateRelease = release.future;
    // Not a definite refusal: the claim stays and the link is used up.
    fixture.sdk.updateResponse = () =>
        http.Response(jsonEncode({'error_code': 'weak_password'}), 500);
    final submitted = controller.submit('fixture-password');
    await fixture.sdk.updateEntered.future;
    container.invalidate(passwordRecoveryAuthorityProvider);
    await container.pump();
    expect(container.read(passwordRecoveryControllerProvider).available, false);
    var captures = 0;
    container.listen(passwordRecoveryAuthorityProvider, (_, _) => captures++);
    release.complete();
    expect(await submitted, PasswordRecoveryResult.unavailable);
    await container.pump();
    expect(
      fixture.sdk.callbacks.recoveryState,
      OwnedAuthRecoveryState.unavailable,
    );
    // Only the published unavailable state rebuilds the form.
    expect(captures, 1);
    expect(container.read(passwordRecoveryControllerProvider).available, false);
    expect(
      await controller.submit('fixture-other-password'),
      PasswordRecoveryResult.unavailable,
    );
    expect(
      (await fixture.sdk.storage.readCallbackIntent())?.phase,
      AuthCallbackPhase.claimed,
    );
    expect(fixture.sdk.passwordUpdates, 1);
  });
}
