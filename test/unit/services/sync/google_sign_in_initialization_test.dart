// SPDX-License-Identifier: MIT
import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_google_sign_in_port.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/services/backup/cloud_providers/google_drive_provider.dart';
import 'package:unboundchat/services/sync/google_sign_in_initialization.dart';

const _fakePublishableKey = 'synthetic-google-initialization-key';

BackendBuildProfile _internalProfile() {
  return DeploymentFixtures.validateForTesting(
    values: <String, Object?>{
      BackendBuildProfileDefines.profile:
          BackendBuildProfile.internalStagingMarker,
      BackendBuildProfileDefines.hermesEnvironment: 'staging',
      BackendBuildProfileDefines.hermesRelayOrigin:
          DeploymentFixtures.internalStagingHermesRelayOrigin,
      BackendBuildProfileDefines.supabaseUrl:
          DeploymentFixtures.internalStagingSupabaseUrl,
      BackendBuildProfileDefines.supabasePublishableKey: _fakePublishableKey,
      BackendBuildProfileDefines.firebaseProjectId:
          DeploymentFixtures.internalStagingFirebaseProjectId,
      BackendBuildProfileDefines.firebaseProjectNumber:
          DeploymentFixtures.internalStagingFirebaseProjectNumber,
      BackendBuildProfileDefines.firebaseAppId:
          DeploymentFixtures.internalStagingFirebaseAppId,
      BackendBuildProfileDefines.androidPackageName:
          DeploymentFixtures.internalStagingAndroidPackageName,
      BackendBuildProfileDefines.googleWebClientId:
          DeploymentFixtures.internalStagingGoogleWebClientId,
      BackendBuildProfileDefines.revenueCatEnabled: false,
      BackendBuildProfileDefines.sentryEnabled: false,
      BackendBuildProfileDefines.serverFreeTierEnabled: false,
    },
    flutterAppFlavor: BackendBuildProfile.internalStagingFlutterFlavor,
    expectedPublishableKeySha256: sha256
        .convert(utf8.encode(_fakePublishableKey))
        .toString(),
  );
}

final class _RecordingGoogleSignInPlatform extends GoogleSignInPlatform
    with MockPlatformInterfaceMixin {
  final initParameters = <InitParameters>[];
  Completer<void>? initGate;
  Object? initError;
  var disconnectCalls = 0;

  @override
  Future<void> init(InitParameters params) {
    initParameters.add(params);
    final error = initError;
    if (error != null) return Future<void>.error(error);
    return initGate?.future ?? Future<void>.value();
  }

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults?> attemptLightweightAuthentication(
    AttemptLightweightAuthenticationParameters params,
  ) async => null;

  @override
  Future<AuthenticationResults> authenticate(
    AuthenticateParameters params,
  ) async {
    return const AuthenticationResults(
      user: GoogleSignInUserData(
        email: 'user@example.test',
        id: 'google-user-1',
        displayName: 'Test User',
      ),
      authenticationTokens: AuthenticationTokenData(idToken: 'id-token'),
    );
  }

  @override
  bool authorizationRequiresUserInteraction() => true;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    return const ClientAuthorizationTokenData(accessToken: 'test-token');
  }

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<void> clearAuthorizationToken(
    ClearAuthorizationTokenParams params,
  ) async {}

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {
    disconnectCalls++;
  }
}

GoogleSignInInitialization _recordingInitialization(
  _RecordingGoogleSignInPlatform platform,
) {
  return GoogleSignInInitialization.forTesting(
    initialize: ({clientId, serverClientId}) {
      return platform.init(
        InitParameters(clientId: clientId, serverClientId: serverClientId),
      );
    },
  );
}

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  late GoogleSignInPlatform originalPlatform;
  late _RecordingGoogleSignInPlatform platform;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    originalPlatform = GoogleSignInPlatform.instance;
    platform = _RecordingGoogleSignInPlatform();
    GoogleSignInPlatform.instance = platform;
  });

  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    debugDefaultTargetPlatformOverride = null;
    GoogleSignInPlatform.instance = originalPlatform;
  });

  test('injected production port retains the process initialization owner', () {
    expect(
      identical(
        GoogleSignInInitialization.ownerFor(platformGoogleAuth.native),
        sharedGoogleSignInInitialization,
      ),
      isTrue,
    );
  });

  test(
    'Drive and connector share one injected fake-port initialization',
    () async {
      final port = FakeGoogleSignInPort();
      addTearDown(port.events.close);
      final drive = GoogleDriveProvider(googleSignInPort: port);
      final connector = GoogleConnectorClientFactory(googleSignInPort: port);
      addTearDown(connector.dispose);
      expect((await drive.signIn()).success, isTrue);
      final session = await connector.authorize(
        operations: const [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.interactive,
      );
      session.close();
      expect(port.calls.where((call) => call == 'initialize'), hasLength(1));
    },
  );

  test('fake distribution port shares the one setup attempt', () async {
    final port = FakeGoogleSignInPort();
    addTearDown(port.events.close);
    final gate = Completer<void>();
    port.initializeReply = gate.future;
    final owner = GoogleSignInInitialization.forPort(port);
    final first = owner.ensureInitialized();
    final second = owner.ensureInitialized();
    expect(identical(first, second), isTrue);
    expect(port.calls, ['initialize']);
    expect(port.serverClientId, DeploymentFixtures.publicGoogleWebClientId);
    gate.complete();
    await first;
    expect(identical(first, owner.ensureInitialized()), isTrue);
  });

  test('public and staging profiles select their own server client', () async {
    final publicInitialization = _recordingInitialization(platform);
    await publicInitialization.ensureInitialized();
    expect(
      platform.initParameters.single.serverClientId,
      DeploymentFixtures.publicGoogleWebClientId,
    );

    platform.initParameters.clear();
    BackendBuildProfile.debugSelectedOverride = _internalProfile();
    final stagingInitialization = _recordingInitialization(platform);
    await stagingInitialization.ensureInitialized();
    expect(
      platform.initParameters.single.serverClientId,
      DeploymentFixtures.internalStagingGoogleWebClientId,
    );
  });

  test(
    'iOS client matches native callback and keeps web token audience',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final initialization = _recordingInitialization(platform);

      await initialization.ensureInitialized();

      expect(
        platform.initParameters.single.clientId,
        '000000000000-exampleexampleexampleexampleexa2.apps.googleusercontent.com',
      );
      expect(
        platform.initParameters.single.serverClientId,
        DeploymentFixtures.publicGoogleWebClientId,
      );
      final clientId = platform.initParameters.single.clientId!;
      expect(clientId, isNot(platform.initParameters.single.serverClientId));
      final plist = XmlDocument.parse(
        File('ios/Runner/Info.plist').readAsStringSync(),
      );
      final schemes = plist
          .findAllElements('key')
          .where((key) => key.innerText == 'CFBundleURLSchemes');
      final registeredSchemes = schemes
          .expand((key) => key.nextElementSibling!.findElements('string'))
          .map((scheme) => scheme.innerText);
      expect(
        registeredSchemes,
        contains(clientId.split('.').reversed.join('.')),
      );
    },
  );

  test(
    'sequential and concurrent callers share one completed future',
    () async {
      platform.initGate = Completer<void>();
      final initialization = _recordingInitialization(platform);

      final first = initialization.ensureInitialized();
      final second = initialization.ensureInitialized();

      expect(identical(first, second), isTrue);
      expect(platform.initParameters, hasLength(1));
      platform.initGate!.complete();
      await Future.wait([first, second]);

      final third = initialization.ensureInitialized();
      expect(identical(first, third), isTrue);
      await third;
      expect(platform.initParameters, hasLength(1));
    },
  );

  test('failed initialization is shared and never attempted again', () async {
    platform.initError = StateError('synthetic initialization failure');
    final initialization = _recordingInitialization(platform);

    final first = initialization.ensureInitialized();
    await expectLater(first, throwsStateError);
    final second = initialization.ensureInitialized();

    expect(identical(first, second), isTrue);
    await expectLater(second, throwsStateError);
    expect(platform.initParameters, hasLength(1));
  });

  test('Drive and connector consumers share one real SDK init', () async {
    BackendBuildProfile.debugSelectedOverride = _internalProfile();
    platform.initGate = Completer<void>();
    final drive = GoogleDriveProvider();
    final connector = GoogleConnectorClientFactory();

    final driveResult = drive.signIn();
    final connectorResult = connector.authorize(
      operations: const [GoogleConnectorOperation.driveMetadataList],
      mode: GoogleConnectorAuthMode.passive,
    );
    await Future<void>.delayed(Duration.zero);

    expect(platform.initParameters, hasLength(1));
    expect(
      platform.initParameters.single.serverClientId,
      DeploymentFixtures.internalStagingGoogleWebClientId,
    );
    platform.initGate!.complete();

    expect((await driveResult).success, isTrue);
    final session = await connectorResult;
    session.close();
    expect(platform.initParameters, hasLength(1));
  });
}
