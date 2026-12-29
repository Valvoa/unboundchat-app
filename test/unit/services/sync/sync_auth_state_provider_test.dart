// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/deployment_fixtures.dart';

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  for (final channel in [
    'KeyringLocked',
    'KeyringUnavailable',
    'StorageError',
  ]) {
    test('snapshot classifies $channel and continues after recovery', () async {
      final auth = MockSyncAuthService();
      final events = StreamController<SyncAuthState>.broadcast(sync: true);
      addTearDown(events.close);
      when(() => auth.authStateStream).thenAnswer((_) => events.stream);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [syncAuthProvider.overrideWithValue(auth)],
      );
      addTearDown(container.dispose);
      container.listen(syncAuthStateProvider, (_, value) {});
      await container.read(syncAuthStateProvider.future);
      events.addError(
        PlatformException(code: channel, message: 'private-canary'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(container.read(syncAuthStateProvider).hasError, isTrue);
      expect(
        lines,
        contains(
          allOf(
            contains('event=sync.authentication.failed'),
            contains('stage=auth_snapshot'),
            contains('providerCode='),
          ),
        ),
      );
      expect(lines.join(), isNot(contains('private-canary')));
      events.add(SyncAuthState.unauthenticated);
      await Future<void>.delayed(Duration.zero);
      expect(
        container.read(syncAuthStateProvider).requireValue,
        SyncAuthState.unauthenticated,
      );
    });
  }
  test(
    'late auth subscribers receive the snapshot and later changes',
    () async {
      final auth = MockSyncAuthService();
      final events = StreamController<SyncAuthState>.broadcast(sync: true);
      addTearDown(events.close);
      var current = SyncAuthState.authenticated;
      when(() => auth.currentState).thenAnswer((_) => current);
      when(() => auth.authStateStream).thenAnswer((_) => events.stream);
      events.add(current);
      final container = ProviderContainer(
        overrides: [syncAuthProvider.overrideWithValue(auth)],
      );
      addTearDown(container.dispose);
      final observed = <SyncAuthState>[];
      container.listen(syncAuthStateProvider, (_, value) {
        if (value.hasValue) observed.add(value.requireValue);
      });

      expect(
        await container
            .read(syncAuthStateProvider.future)
            .timeout(const Duration(seconds: 1)),
        SyncAuthState.authenticated,
      );
      current = SyncAuthState.unauthenticated;
      events.add(current);
      await Future<void>.delayed(Duration.zero);
      expect(
        observed,
        containsAllInOrder([
          SyncAuthState.authenticated,
          SyncAuthState.unauthenticated,
        ]),
      );
    },
  );
  test(
    'auth stream errors retain diagnostics and permit later auth events',
    () async {
      final auth = MockSyncAuthService();
      final events = StreamController<SyncAuthState>.broadcast(sync: true);
      addTearDown(events.close);
      when(() => auth.authStateStream).thenAnswer((_) => events.stream);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [syncAuthProvider.overrideWithValue(auth)],
      );
      addTearDown(container.dispose);
      container.listen(syncAuthStateProvider, (_, value) {});
      await container.read(syncAuthStateProvider.future);
      events.addError(StateError('fixture auth stream unavailable'));
      await Future<void>.delayed(Duration.zero);
      expect(container.read(syncAuthStateProvider).hasError, isTrue);
      expect(
        lines,
        contains(
          allOf(
            contains('event=sync.authentication.failed'),
            contains('errorCode=sync_auth_state_invalid'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      events.add(SyncAuthState.authenticated);
      await Future<void>.delayed(Duration.zero);
      expect(
        container.read(syncAuthStateProvider).requireValue,
        SyncAuthState.authenticated,
      );
    },
  );
}
