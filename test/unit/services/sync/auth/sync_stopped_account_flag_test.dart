// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_types.dart'
    show SyncStatusReason;

import '../../../../helpers/fake_sync_server.dart';
import '../../../../helpers/s7_retention_fixture.dart';

final class _AuthEvents extends Mock implements GoTrueClient {
  final changes = StreamController<AuthState>.broadcast(sync: true);

  User? user;

  @override
  User? get currentUser => user;

  @override
  Stream<AuthState> get onAuthStateChange => changes.stream;

  void signIn(String id) {
    final next = User(
      id: id,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      createdAt: '',
    );
    user = next;
    changes.add(
      AuthState(
        AuthChangeEvent.signedIn,
        Session(accessToken: 'fixture', tokenType: 'bearer', user: next),
      ),
    );
  }

  void signOutEvent() {
    user = null;
    changes.add(const AuthState(AuthChangeEvent.signedOut, null));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'ordinary sign-out leaves the flag clear after switching to Guest',
    () async {
      final fixture = await S7Fixture.start();
      final container = fixture.container;

      await container.read(syncAuthProvider).signOut();

      expect(container.read(isSyncAuthenticatedProvider), isFalse);
      expect(container.read(syncStoppedAccountFlagProvider), isNull);
    },
  );

  test(
    'first-time sync setup is still authenticated and has no S7 evidence',
    () async {
      final fixture = await S7Fixture.start(hasExistingCloudCopy: false);
      final auth = fixture.container.read(syncAuthProvider);
      expect(
        await auth.getCloudAccountState(),
        SyncCloudAccountState.setupRequired,
      );
      expect(await auth.ensureCurrentResetGeneration(), isFalse);
      expect(auth.isAuthenticated, isTrue);
      expect(fixture.container.read(syncStoppedAccountFlagProvider), isNull);
    },
  );

  test(
    'a failed profile read reports a sync error and has no S7 evidence',
    () async {
      final fixture = await S7Fixture.start();
      final auth = fixture.container.read(syncAuthProvider);
      fixture.server.injectFailure(FakeFailure.profileReadUnavailable);
      await expectLater(
        auth.ensureCurrentResetGeneration(),
        throwsA(
          isA<SyncReasonException>().having(
            (error) => error.reason,
            'reason',
            SyncStatusReason.accountValidityCheckFailed,
          ),
        ),
      );
      expect(auth.isAuthenticated, isTrue);
      expect(fixture.container.read(syncStoppedAccountFlagProvider), isNull);
    },
  );

  for (final userId in [s7AccountId, 'another-account']) {
    test('sign-in as $userId clears S7 even after a later sign-out', () {
      final container = ProviderContainer();
      final auth = _AuthEvents();
      addTearDown(auth.changes.close);
      addTearDown(container.dispose);
      container
          .read(syncStoppedAccountFlagProvider.notifier)
          .recordWipedAccountSignOut(auth);
      expect(
        container.read(syncStoppedAccountFlagProvider),
        SyncStoppedAccountFlag.oldBuildWipe,
      );

      auth.signIn(userId);

      expect(container.read(syncStoppedAccountFlagProvider), isNull);
      auth.signOutEvent();
      expect(container.read(syncStoppedAccountFlagProvider), isNull);
    });
  }

  test('an SDK observation error clears the flag and records degradation', () {
    final container = ProviderContainer();
    final auth = _AuthEvents();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    addTearDown(auth.changes.close);
    addTearDown(container.dispose);
    container
        .read(syncStoppedAccountFlagProvider.notifier)
        .recordWipedAccountSignOut(auth);

    auth.changes.addError(StateError('synthetic SDK observation error'));

    expect(container.read(syncStoppedAccountFlagProvider), isNull);
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.auth_observation.degraded'),
          contains('operation=stopped_account_evidence'),
        ),
      ),
    );
  });

  test('the flag cannot be recorded while an account is signed in', () {
    final container = ProviderContainer();
    final auth = _AuthEvents()..signIn('replacement');
    addTearDown(auth.changes.close);
    addTearDown(container.dispose);
    container
        .read(syncStoppedAccountFlagProvider.notifier)
        .recordWipedAccountSignOut(auth);
    expect(container.read(syncStoppedAccountFlagProvider), isNull);
  });

  test(
    'a new app container has no evidence from an earlier real wipe',
    () async {
      final fixture = await S7Fixture.start();
      await fixture.applyBuild434Tombstone();
      await fixture.container
          .read(syncAuthProvider)
          .ensureCurrentResetGeneration();
      expect(
        fixture.container.read(syncStoppedAccountFlagProvider),
        SyncStoppedAccountFlag.oldBuildWipe,
      );

      final restarted = ProviderContainer();
      addTearDown(restarted.dispose);
      expect(restarted.read(syncStoppedAccountFlagProvider), isNull);
    },
  );
}
