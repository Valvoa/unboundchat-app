// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';

import '../../../helpers/deployment_fixtures.dart';

ByocReleasePins _pins({
  String version = '1.2.3',
  String? digest,
  String? commit,
}) => ByocReleasePins(
  connectorVersion: version,
  connectorSha256: digest ?? 'a' * 64,
  hermesCommit: commit ?? 'b' * 40,
);

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  test('production pins the published signed connector release', () {
    final pins = ByocReleasePins.current!;
    expect(pins.connectorVersion, '0.3.13');
    expect(
      pins.connectorSha256,
      '32ec99cd07a47aac62c953e8c8ce2ff1d5de9d04e192122601faddcd1d76f84e',
    );
    expect(pins.hermesCommit, 'd923a5eb487a17c0a68801bba9ef0f56c81040a8');
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(
      container.read(byocReleasePinsProvider)!.connectorVersion,
      pins.connectorVersion,
    );
  });

  test('selected deployment keeps the trusted release pins', () {
    final production = ByocReleasePins.current!;
    final values = DeploymentFixtures.values('staging')
      ..[BackendBuildProfileDefines.connectorReleaseBaseUrl] =
          'https://staging.example.test/connector';
    BackendBuildProfile.debugSelectedOverride = BackendBuildProfile.fromValues(
      values,
    );
    final staging = ByocReleasePins.current!;
    expect(staging.connectorVersion, production.connectorVersion);
    expect(staging.connectorSha256, production.connectorSha256);
    expect(staging.hermesCommit, production.hermesCommit);
  });

  test('an empty connector URL keeps the entry hidden even with a mailbox', () {
    final values = DeploymentFixtures.values('production')
      ..[BackendBuildProfileDefines.connectorReleaseBaseUrl] = '';
    BackendBuildProfile.debugSelectedOverride = BackendBuildProfile.fromValues(
      values,
    );
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(
          () => _Identity(LocalDataIdentity.authenticated('test-account')),
        ),
        localDataPartitionAccessProvider.overrideWith(
          () => _PartitionAccess(LocalDataPartitionAccess.ready),
        ),
        hermesRelayBaseUriProvider.overrideWithValue(
          Uri.parse('https://mailbox.example'),
        ),
      ],
    );
    addTearDown(container.dispose);
    expect(ByocReleasePins.current, isNull);
    expect(container.read(byocEntryPinsProvider), isNull);
  });

  for (final version in ['0.0.0', '1.2.3', '1.2.3-rc.1+build.01']) {
    test('accepts semver $version', () {
      expect(_pins(version: version).connectorVersion, version);
    });
  }
  for (final version in [
    '',
    'v1.2.3',
    '1.2',
    '01.2.3',
    '1.2.3-01',
    '1.2.3-',
    '1.2.3+',
    '1.2.3\n',
  ]) {
    test('refuses malformed semver ${version.length}: $version', () {
      expect(() => _pins(version: version), throwsFormatException);
    });
  }
  test('digest must be exactly 64 lower-case hex characters', () {
    for (final digest in [
      'a' * 63,
      'a' * 65,
      'A' * 64,
      'g' * 64,
      '${'a' * 64}\n',
    ]) {
      expect(() => _pins(digest: digest), throwsFormatException);
    }
  });
  test('commit must be exactly 40 hex characters', () {
    expect(_pins(commit: 'A' * 40).hermesCommit, 'A' * 40);
    for (final commit in ['a' * 39, 'a' * 41, 'g' * 40, '${'a' * 40}\n']) {
      expect(() => _pins(commit: commit), throwsFormatException);
    }
  });

  test('release gate logs presence changes without any release contents', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer(
      overrides: [
        byocReleasePinsProvider.overrideWithValue(null),
        localDataIdentityProvider.overrideWith(
          () => _Identity(LocalDataIdentity.authenticated('test-account')),
        ),
        localDataPartitionAccessProvider.overrideWith(
          () => _PartitionAccess(LocalDataPartitionAccess.ready),
        ),
        hermesRelayBaseUriProvider.overrideWithValue(
          Uri.parse('https://mailbox.example'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(byocEntryPinsProvider, (_, _) {});
    addTearDown(subscription.close);
    expect(subscription.read(), isNull);
    final pins = _pins();
    container.updateOverrides([
      byocReleasePinsProvider.overrideWithValue(pins),
      localDataIdentityProvider.overrideWith(
        () => _Identity(LocalDataIdentity.authenticated('test-account')),
      ),
      localDataPartitionAccessProvider.overrideWith(
        () => _PartitionAccess(LocalDataPartitionAccess.ready),
      ),
      hermesRelayBaseUriProvider.overrideWithValue(
        Uri.parse('https://mailbox.example'),
      ),
    ]);
    expect(container.read(byocEntryPinsProvider), same(pins));
    container.updateOverrides([
      byocReleasePinsProvider.overrideWithValue(null),
      localDataIdentityProvider.overrideWith(
        () => _Identity(LocalDataIdentity.authenticated('test-account')),
      ),
      localDataPartitionAccessProvider.overrideWith(
        () => _PartitionAccess(LocalDataPartitionAccess.ready),
      ),
      hermesRelayBaseUriProvider.overrideWithValue(
        Uri.parse('https://mailbox.example'),
      ),
    ]);
    expect(container.read(byocEntryPinsProvider), isNull);
    final entries = logs
        .where((line) => line.contains('byoc_entry_visibility'))
        .toList();
    expect(entries, hasLength(3));
    expect(entries.first, contains('hidden'));
    expect(entries[1], contains('shown'));
    expect(entries.last, contains('hidden'));
    for (final line in entries) {
      expect(line, contains('pinsPresent'));
      for (final secret in [
        pins.connectorVersion,
        pins.connectorSha256,
        pins.hermesCommit,
      ]) {
        expect(line, isNot(contains(secret)));
      }
    }
  });
}

class _PartitionAccess extends LocalDataPartitionAccessNotifier {
  _PartitionAccess(this.access);
  final LocalDataPartitionAccess access;
  @override
  LocalDataPartitionAccess build() => access;
}

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataIdentity build() => identity;
}
