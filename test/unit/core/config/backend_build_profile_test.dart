// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';

import '../../../helpers/deployment_fixtures.dart';

void main() {
  test('every required field is checked, with a stable safe error', () {
    for (final key in BackendBuildProfileDefines.ownedKeys) {
      final values = DeploymentFixtures.values('production')..remove(key);
      expect(
        () => BackendBuildProfile.fromValues(values),
        throwsA(
          isA<BackendBuildProfileException>().having(
            (error) => error.failure,
            'failure',
            BackendBuildProfileFailure.unexpectedFields,
          ),
        ),
        reason: key,
      );
    }
  });

  test('wrong types and malformed values do not leak input', () {
    for (final key in BackendBuildProfileDefines.ownedKeys) {
      final values = DeploymentFixtures.values('production')..[key] = [];
      expect(
        () => BackendBuildProfile.fromValues(values),
        throwsA(isA<BackendBuildProfileException>()),
        reason: key,
      );
    }
    for (final entry in {
      BackendBuildProfileDefines.profile: 'private-canary',
      BackendBuildProfileDefines.supabaseUrl: 'http://private-canary',
      BackendBuildProfileDefines.hermesRelayOrigin: 'https://example.test/path',
      BackendBuildProfileDefines.supabasePublishableKey: 'private-canary',
      BackendBuildProfileDefines.hermesRelayFallbackPort: 65536,
      BackendBuildProfileDefines.hermesRelayFallbackHost:
          'https://private-canary',
      BackendBuildProfileDefines.googleWebClientId: 'private-canary',
      BackendBuildProfileDefines.anonymousEmailDomain: 'bad@private-canary',
    }.entries) {
      final values = DeploymentFixtures.values('production')
        ..[entry.key] = entry.value;
      try {
        BackendBuildProfile.fromValues(values);
        fail('invalid profile accepted');
      } on BackendBuildProfileException catch (error) {
        expect(error.toString(), isNot(contains('private-canary')));
      }
    }
  });

  test('compiled JSON boolean and port transport has the same values', () {
    for (final name in ['production', 'staging', 'example']) {
      final values = DeploymentFixtures.values(name);
      final profile = BackendBuildProfile.fromValues(
        values.map((key, value) => MapEntry(key, '$value')),
        compiled: true,
      );
      final typed = BackendBuildProfile.fromValues(values);
      expect(profile.kind, typed.kind);
      expect(profile.supabaseUrl, typed.supabaseUrl);
      expect(profile.revenueCatEnabled, typed.revenueCatEnabled);
      expect(profile.hermesRelayFallbackPort, typed.hermesRelayFallbackPort);
      expect(profile.connectorReleaseBaseUrl, typed.connectorReleaseBaseUrl);
    }
  });

  test('forks can supply their own checked backend identity', () {
    final values = DeploymentFixtures.values('production')
      ..[BackendBuildProfileDefines.supabaseUrl] = 'https://fork.example.test'
      ..[BackendBuildProfileDefines.hermesRelayOrigin] =
          'https://relay.example.test'
      ..[BackendBuildProfileDefines.androidPackageName] = 'org.example.fork';
    final profile = BackendBuildProfile.fromValues(values);
    expect(profile.supabaseUrl, 'https://fork.example.test');
    expect(profile.androidPackageName, 'org.example.fork');
  });

  test('an example marker cannot activate optional remote services', () {
    for (final key in [
      BackendBuildProfileDefines.sentryDsn,
      BackendBuildProfileDefines.revenueCatWebApiKey,
      BackendBuildProfileDefines.updateManifestUrl,
      BackendBuildProfileDefines.supportEndpoint,
      BackendBuildProfileDefines.connectorReleaseBaseUrl,
    ]) {
      final values = DeploymentFixtures.values('example')
        ..[key] = 'https://example.test';
      expect(
        () => BackendBuildProfile.fromValues(values),
        throwsA(isA<BackendBuildProfileException>()),
        reason: key,
      );
    }
  });

  test('connector release base is an optional HTTPS shell-safe directory', () {
    for (final value in [
      '',
      'https://connector.example.test',
      'https://connector.example.test:8443/releases/connector-v1',
    ]) {
      final values = DeploymentFixtures.values('production')
        ..[BackendBuildProfileDefines.connectorReleaseBaseUrl] = value;
      expect(
        BackendBuildProfile.fromValues(values).connectorReleaseBaseUrl,
        value,
      );
    }
    for (final value in [
      'http://private-canary/connector',
      'https:///connector',
      'https://private-canary@example.test/connector',
      'https://example.test/connector?private-canary',
      'https://example.test/connector#private-canary',
      'https://example.test/connector/',
      'https://example.test/../private-canary',
      'https://example.test/a//private-canary',
      'https://example.test/private-canary%0A',
      'https://example.test/private-canary\n',
      r'https://example.test/$(private-canary)',
      'https://example.test/`private-canary`',
      "https://example.test/'private-canary'",
    ]) {
      final values = DeploymentFixtures.values('production')
        ..[BackendBuildProfileDefines.connectorReleaseBaseUrl] = value;
      expect(
        () => BackendBuildProfile.fromValues(values),
        throwsA(
          isA<BackendBuildProfileException>().having(
            (error) => error.toString(),
            'safe message',
            isNot(contains('private-canary')),
          ),
        ),
      );
    }
  });

  test('native flavor and backend cannot be mixed', () {
    expect(
      () => BackendBuildProfile.validateDefinesFile(
        jsonEncode(DeploymentFixtures.values('staging')),
        flutterAppFlavor: 'public',
      ),
      throwsA(isA<BackendBuildProfileException>()),
    );
  });

  test('combined Android flavors keep backend identity checks', () {
    for (final pair in [
      ('playPublic', 'production'),
      ('playPublic', 'example'),
      ('playInternalStaging', 'staging'),
      ('fossPublic', 'example'),
      ('fossPublic', 'production'),
    ]) {
      expect(
        BackendBuildProfile.validateDefinesFile(
          jsonEncode(DeploymentFixtures.values(pair.$2)),
          flutterAppFlavor: pair.$1,
        ).kind,
        BackendBuildProfile.fromValues(DeploymentFixtures.values(pair.$2)).kind,
      );
    }
    for (final pair in [
      ('playPublic', 'staging'),
      ('playInternalStaging', 'production'),
      ('fossPublic', 'staging'),
      ('fossInternalStaging', 'staging'),
    ]) {
      expect(
        () => BackendBuildProfile.validateDefinesFile(
          jsonEncode(DeploymentFixtures.values(pair.$2)),
          flutterAppFlavor: pair.$1,
        ),
        throwsA(
          isA<BackendBuildProfileException>().having(
            (error) => error.failure,
            'failure',
            BackendBuildProfileFailure.flavorMismatch,
          ),
        ),
      );
    }
  });

  test(
    'JSON rejects malformed and duplicate fields without source excerpts',
    () {
      for (final source in [
        '{"private-canary":',
        '{"a":"one","a":"two"}',
        r'{"a":"one","\u0061":"two"}',
        '[]',
      ]) {
        try {
          decodeBackendBuildProfileJson(source);
          fail('invalid JSON accepted');
        } on BackendBuildProfileException catch (error) {
          expect(error.safeMessage, isNot(contains('private-canary')));
        }
      }
    },
  );
}
