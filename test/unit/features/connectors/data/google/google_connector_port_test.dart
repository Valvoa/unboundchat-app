// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';

import '../../../../../helpers/deployment_fixtures.dart';
import '../../../../../helpers/fake_google_sign_in_port.dart';
// ignore: avoid_relative_lib_imports
import '../../../../../../packages/platform_foss/lib/unbound_platform.dart'
    as foss;

void main() {
  late FakeGoogleSignInPort port;
  late GoogleConnectorClientFactory factory;
  late GoogleSignInConnectorAdapter adapter;

  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    port = FakeGoogleSignInPort();
    adapter = GoogleSignInConnectorAdapter(googleSignInPort: port);
    factory = GoogleConnectorClientFactory(signInAdapter: adapter);
  });
  tearDown(() async {
    factory.dispose();
    await port.events.close();
    debugDefaultTargetPlatformOverride = null;
    BackendBuildProfile.debugSelectedOverride = null;
  });

  test(
    'native cancellation event is diagnostic cancellation and revokes identity',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      port.events.add(GoogleAuthenticationSignIn(port.account));
      await Future<void>.delayed(Duration.zero);
      expect(adapter.currentIdentity, isNotNull);
      port.events.addError(
        const GoogleAuthException(code: GoogleAuthErrorCode.canceled),
      );
      await Future<void>.delayed(Duration.zero);
      expect(adapter.currentIdentity, isNull);
      final output = logs.join('\n');
      expect(output, contains('auth.google_sign_in.cancelled'));
      expect(output, contains('reason=user_cancelled'));
      expect(output, contains('errorCode=sync_auth_cancelled'));
      expect(output, isNot(contains('auth.google_sign_in.failed')));
    },
  );

  Future<GoogleConnectorAuthorizedSession> authorize({bool passive = false}) =>
      factory.authorize(
        operations: const [GoogleConnectorOperation.driveMetadataList],
        mode: passive
            ? GoogleConnectorAuthMode.passive
            : GoogleConnectorAuthMode.interactive,
        expectedProviderAccountIdHash: const GoogleConnectorSignInIdentity(
          id: 'account-a',
          email: 'a@example.test',
        ).providerAccountIdHash,
      );

  test(
    'fake port receives the same init, prompt, scope and revoke order',
    () async {
      final session = await authorize();
      expect(port.calls, [
        'initialize',
        'supportsAuthenticate',
        'authenticate',
        'headers',
        'headers',
      ]);
      expect(port.hints.single, session.requiredScopes);
      expect(
        port.headerRequests.map((request) => [request.prompt, request.scopes]),
        [
          [true, session.requiredScopes],
          [false, session.requiredScopes],
        ],
      );
      expect(port.serverClientId, DeploymentFixtures.publicGoogleWebClientId);
      await factory.disconnect();
      expect(port.calls.last, 'disconnect');
      expect(adapter.currentIdentity, isNull);
      session.close();
    },
  );

  test('sign-out during headers cannot publish old authorization', () async {
    final gate = Completer<Map<String, String>?>();
    port.headersReply = gate.future;
    final pending = authorize();
    final refusal = expectLater(
      pending,
      throwsA(isA<GoogleConnectorAuthException>()),
    );
    while (port.headerRequests.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    port.events.add(const GoogleAuthenticationSignOut());
    await Future<void>.delayed(Duration.zero);
    gate.complete(port.headers);
    await refusal;
    expect(adapter.currentIdentity, isNull);
  });

  test('same-id replacement revokes the returned account handle', () async {
    final session = await authorize();
    final epoch = adapter.authorizationEpoch;
    port.events.add(GoogleAuthenticationSignIn(FakeGoogleAccount(port)));
    await Future<void>.delayed(Duration.zero);
    expect(adapter.authorizationEpoch, epoch + 1);
    session.close();
  });

  test('Apple passive restore uses the fake port without a prompt', () async {
    port.restoreReply = Future.value(port.account);
    final session = await authorize(passive: true);
    expect(port.calls, ['initialize', 'restore', 'headers']);
    expect(port.headerRequests.single.prompt, isFalse);
    session.close();
  });

  test(
    'Android passive restore uses only the no-resolution port call',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      port.passiveReply = {
        'hasResolution': false,
        'id': 'account-a',
        'email': 'a@example.test',
        'accessToken': 'synthetic-passive-token',
        'grantedScopes': requiredGoogleConnectorScopesForOperations(const [
          GoogleConnectorOperation.driveMetadataList,
        ]),
      };
      final session = await authorize(passive: true);
      expect(port.calls, ['initialize', 'passiveAndroid']);
      expect(port.hints, isEmpty);
      session.close();
    },
  );

  test(
    'token rejection clears the exact token through the fake port',
    () async {
      await adapter.initialize();
      await adapter.clearAuthorizationToken('rejected-synthetic-token');
      expect(port.cleared, ['rejected-synthetic-token']);
    },
  );

  test(
    'FOSS connector refuses before initialization or Android channel',
    () async {
      factory.dispose();
      factory = GoogleConnectorClientFactory(
        googleSignInPort: foss.platformGoogleAuth.native,
      );
      await expectLater(
        authorize(),
        throwsA(
          isA<GoogleConnectorAuthException>().having(
            (e) => e.type,
            'type',
            GoogleConnectorAuthErrorType.authUnavailable,
          ),
        ),
      );
    },
  );
}
