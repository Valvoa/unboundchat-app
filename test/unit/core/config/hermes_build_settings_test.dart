// SPDX-License-Identifier: MIT
import '../../../helpers/deployment_fixtures.dart';

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/hermes_build_settings.dart';

const _fakeKey = 'synthetic-hermes-settings-key';

BackendBuildProfile _stagingProfile() {
  final values = <String, Object?>{
    BackendBuildProfileDefines.profile:
        BackendBuildProfile.internalStagingMarker,
    BackendBuildProfileDefines.hermesEnvironment: 'staging',
    BackendBuildProfileDefines.hermesRelayOrigin:
        DeploymentFixtures.internalStagingHermesRelayOrigin,
    BackendBuildProfileDefines.supabaseUrl:
        DeploymentFixtures.internalStagingSupabaseUrl,
    BackendBuildProfileDefines.supabasePublishableKey: _fakeKey,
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
  };
  return DeploymentFixtures.validateForTesting(
    values: values,
    flutterAppFlavor: BackendBuildProfile.internalStagingFlutterFlavor,
    expectedPublishableKeySha256: sha256
        .convert(utf8.encode(_fakeKey))
        .toString(),
  );
}

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  test('environment and artifact values parse only exact spellings', () {
    for (final environment in HermesBuildEnvironment.values) {
      expect(HermesBuildEnvironment.tryParse(environment.value), environment);
    }
    for (final artifact in HermesArtifactClass.values) {
      expect(HermesArtifactClass.tryParse(artifact.value), artifact);
    }

    for (final value in ['Off', 'off ', ' staging', 'custom']) {
      expect(HermesBuildEnvironment.tryParse(value), isNull, reason: value);
    }
    for (final value in ['Store', 'store ', ' internal', 'custom']) {
      expect(HermesArtifactClass.tryParse(value), isNull, reason: value);
    }
  });

  test('artifact policy covers every environment and artifact pair', () {
    final expected = <(HermesBuildEnvironment, HermesArtifactClass), bool>{
      (HermesBuildEnvironment.off, HermesArtifactClass.development): true,
      (HermesBuildEnvironment.off, HermesArtifactClass.internal): true,
      (HermesBuildEnvironment.off, HermesArtifactClass.store): true,
      (HermesBuildEnvironment.staging, HermesArtifactClass.development): true,
      (HermesBuildEnvironment.staging, HermesArtifactClass.internal): true,
      (HermesBuildEnvironment.staging, HermesArtifactClass.store): false,
      (HermesBuildEnvironment.production, HermesArtifactClass.development):
          true,
      (HermesBuildEnvironment.production, HermesArtifactClass.internal): false,
      (HermesBuildEnvironment.production, HermesArtifactClass.store): true,
    };

    for (final environment in HermesBuildEnvironment.values) {
      for (final artifact in HermesArtifactClass.values) {
        expect(
          isHermesEnvironmentAllowedForArtifact(
            environment: environment,
            artifact: artifact,
          ),
          expected[(environment, artifact)],
          reason: '${environment.value}/${artifact.value}',
        );
      }
    }
  });

  test('off emits only the environment define for every artifact', () {
    for (final artifact in HermesArtifactClass.values) {
      final settings = HermesBuildSettings.resolve(
        environment: HermesBuildEnvironment.off,
        artifact: artifact,
      );

      expect(settings.relayOrigin, isNull);
      expect(settings.dartDefineArguments, [
        '--dart-define-from-file=config/production.json',
        '--dart-define=UNBOUND_DISABLE_HERMES=true',
      ]);
      expect(settings.flutterArguments, [
        '--flavor',
        'public',
        '--dart-define-from-file=config/production.json',
        '--dart-define=UNBOUND_DISABLE_HERMES=true',
      ]);
    }
  });

  test('staging emits its exact pinned origin for non-store artifacts', () {
    for (final artifact in [
      HermesArtifactClass.development,
      HermesArtifactClass.internal,
    ]) {
      final settings = HermesBuildSettings.resolve(
        environment: HermesBuildEnvironment.staging,
        artifact: artifact,
        backendProfile: _stagingProfile(),
        definesFilePath: 'android/app/android-internal-staging.defines.json',
      );

      expect(
        settings.relayOrigin,
        DeploymentFixtures.staging.hermesRelayOrigin,
      );
      expect(settings.dartDefineArguments, [
        '--dart-define-from-file='
            'android/app/android-internal-staging.defines.json',
      ]);
      expect(settings.flutterArguments, [
        '--flavor',
        'internalStaging',
        '--dart-define-from-file='
            'android/app/android-internal-staging.defines.json',
      ]);
    }
  });

  test('staging cannot be selected as a relay-only partial profile', () {
    expect(
      () => HermesBuildSettings.resolve(
        environment: HermesBuildEnvironment.staging,
        artifact: HermesArtifactClass.internal,
      ),
      throwsA(isA<HermesBuildSettingsException>()),
    );
  });

  test('store staging is rejected', () {
    expect(
      () => HermesBuildSettings.resolve(
        environment: HermesBuildEnvironment.staging,
        artifact: HermesArtifactClass.store,
      ),
      throwsA(
        isA<HermesBuildSettingsException>().having(
          (error) => error.failure,
          'failure',
          HermesBuildSettingsFailure.environmentNotAllowed,
        ),
      ),
    );
  });

  test('production resolves its fixed origin for development and store', () {
    expect(hermesProductionRelayOrigin, 'https://hermes.unboundchat.net');

    for (final artifact in [
      HermesArtifactClass.development,
      HermesArtifactClass.store,
    ]) {
      final settings = HermesBuildSettings.resolve(
        environment: HermesBuildEnvironment.production,
        artifact: artifact,
      );
      expect(settings.relayOrigin, 'https://hermes.unboundchat.net');
      expect(settings.flutterFlavor, BackendBuildProfile.publicFlutterFlavor);
      expect(settings.definesFilePath, 'config/production.json');
    }
  });

  test('internal production is forbidden independently of configuration', () {
    expect(
      () => HermesBuildSettings.resolve(
        environment: HermesBuildEnvironment.production,
        artifact: HermesArtifactClass.internal,
      ),
      throwsA(
        isA<HermesBuildSettingsException>().having(
          (error) => error.failure,
          'failure',
          HermesBuildSettingsFailure.environmentNotAllowed,
        ),
      ),
    );
  });
}
