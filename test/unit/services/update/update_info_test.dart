// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/update/update_info.dart';

void main() {
  group('UpdateManifestVerifier', () {
    test('accepts a valid signed v2 manifest', () async {
      final fixture = await _signedFixture();

      final update = await fixture.verifier.verifyAndParse(fixture.manifest);

      expect(update.version, '1.6.0');
      expect(update.buildNumber, 500);
      expect(update.hasVerifiedWindowsArtifact, isTrue);
      expect(update.windowsUpdateEnabled, isTrue);
      expect(update.canInstallWindowsUpdate, isTrue);
      expect(update.installerSha256, 'a' * 64);
      expect(update.authenticodePublisher, 'CN=UnboundChat Test Publisher');
    });

    test('ignores unsigned compatibility fields', () async {
      final fixture = await _signedFixture();
      fixture.manifest['version'] = '99.0.0';
      fixture.manifest['download_url'] = 'https://attacker.invalid/payload.exe';

      final update = await fixture.verifier.verifyAndParse(fixture.manifest);

      expect(update.version, '1.6.0');
      expect(
        update.downloadUrl,
        'https://releases.unboundchat.net/v1.6.0/UnboundChat-Setup.exe',
      );
    });

    test('rejects a tampered signed payload', () async {
      final fixture = await _signedFixture();
      final payload =
          jsonDecode(
                utf8.decode(
                  _decode(fixture.manifest['signed_payload']! as String),
                ),
              )
              as Map<String, dynamic>;
      payload['version'] = '9.9.9';
      fixture.manifest['signed_payload'] = _encode(
        utf8.encode(jsonEncode(payload)),
      );

      await expectLater(
        fixture.verifier.verifyAndParse(fixture.manifest),
        _throwsManifestCode('update_manifest_signature_invalid'),
      );
    });

    test('rejects a tampered signature', () async {
      final fixture = await _signedFixture();
      final signature = _decode(fixture.manifest['signature']! as String);
      signature[0] ^= 0xff;
      fixture.manifest['signature'] = _encode(signature);

      await expectLater(
        fixture.verifier.verifyAndParse(fixture.manifest),
        _throwsManifestCode('update_manifest_signature_invalid'),
      );
    });

    test('rejects a signed installer from an unpinned origin', () async {
      final fixture = await _signedFixture(
        payloadOverrides: {
          'download_url': 'https://attacker.invalid/UnboundChat-Setup.exe',
        },
      );

      await expectLater(
        fixture.verifier.verifyAndParse(fixture.manifest),
        _throwsManifestCode('update_download_origin_invalid'),
      );
    });

    for (final entry in <String, String>{
      'an origin-suffix hostname':
          'https://releases.unboundchat.net.attacker.invalid/v1.6.0/UnboundChat-Setup.exe',
      'userinfo':
          'https://attacker@releases.unboundchat.net/v1.6.0/UnboundChat-Setup.exe',
      'a non-default port':
          'https://releases.unboundchat.net:444/v1.6.0/UnboundChat-Setup.exe',
      'a query string':
          'https://releases.unboundchat.net/v1.6.0/UnboundChat-Setup.exe?source=other',
      'an encoded path':
          'https://releases.unboundchat.net/v1.6.0/%55nboundChat-Setup.exe',
      'a mismatched version path':
          'https://releases.unboundchat.net/v9.9.9/UnboundChat-Setup.exe',
    }.entries) {
      test('rejects ${entry.key} in the signed installer URL', () async {
        final fixture = await _signedFixture(
          payloadOverrides: {'download_url': entry.value},
        );

        await expectLater(
          fixture.verifier.verifyAndParse(fixture.manifest),
          _throwsManifestCode('update_download_origin_invalid'),
        );
      });
    }

    test('rejects an unknown signed manifest version', () async {
      final fixture = await _signedFixture(
        payloadOverrides: {'manifest_version': 3},
      );

      await expectLater(
        fixture.verifier.verifyAndParse(fixture.manifest),
        _throwsManifestCode('update_manifest_version_unsupported'),
      );
    });

    test('honors the signed Windows update kill switch', () async {
      final fixture = await _signedFixture(
        payloadOverrides: {'windows_update_enabled': false},
      );

      final update = await fixture.verifier.verifyAndParse(fixture.manifest);

      expect(update.windowsUpdateEnabled, isFalse);
      expect(update.hasVerifiedWindowsArtifact, isTrue);
      expect(update.canInstallWindowsUpdate, isFalse);
    });

    test('signed Android-only manifest carries no Windows artifact', () async {
      final fixture = await _signedFixture(
        payloadOverrides: {
          'windows_update_enabled': false,
          'download_url': null,
          'file_size': null,
          'installer_sha256': null,
          'authenticode_publisher': null,
          'android_download_url':
              'https://releases.unboundchat.net/v1.6.0/android/UnboundChat-1.6.0+500-direct.apk',
          'android_file_size': 10,
          'android_sha256': 'b' * 64,
        },
      );
      final update = await fixture.verifier.verifyAndParse(fixture.manifest);
      expect(update.hasVerifiedAndroidArtifact, isTrue);
      expect(update.hasVerifiedWindowsArtifact, isFalse);
      expect(update.windowsUpdateEnabled, isFalse);
      expect(update.canInstallWindowsUpdate, isFalse);
      expect(update.downloadUrl, isEmpty);
    });

    for (final testCase in [
      (
        name: 'enabled Windows without an artifact',
        enabled: true,
        partial: false,
      ),
      (
        name: 'partially described disabled Windows',
        enabled: false,
        partial: true,
      ),
      (name: 'neither Windows nor Android', enabled: false, partial: false),
    ]) {
      test('rejects signed ${testCase.name}', () async {
        final fixture = await _signedFixture(
          payloadOverrides: {
            'windows_update_enabled': testCase.enabled,
            'download_url': testCase.partial
                ? 'https://releases.unboundchat.net/v1.6.0/UnboundChat-Setup.exe'
                : null,
            'file_size': null,
            'installer_sha256': null,
            'authenticode_publisher': null,
          },
        );
        await expectLater(
          fixture.verifier.verifyAndParse(fixture.manifest),
          throwsA(isA<UpdateManifestException>()),
        );
      });
    }

    test('rejects a signed APK link outside the exact release path', () async {
      final fixture = await _signedFixture(
        payloadOverrides: {
          'android_download_url': 'https://attacker.invalid/app.apk',
          'android_file_size': 10,
          'android_sha256': 'b' * 64,
        },
      );

      await expectLater(
        fixture.verifier.verifyAndParse(fixture.manifest),
        _throwsManifestCode('update_download_origin_invalid'),
      );
    });

    test('unsigned direct installer cannot be installed in-app', () async {
      final fixture = await _signedFixture(
        payloadOverrides: {'authenticode_publisher': null},
      );

      final update = await fixture.verifier.verifyAndParse(fixture.manifest);

      expect(update.windowsUpdateEnabled, isTrue);
      expect(update.hasVerifiedWindowsArtifact, isFalse);
      expect(update.canInstallWindowsUpdate, isFalse);
    });
  });
}

Matcher _throwsManifestCode(String code) => throwsA(
  isA<UpdateManifestException>().having((error) => error.code, 'code', code),
);

Future<_SignedFixture> _signedFixture({
  Map<String, dynamic> payloadOverrides = const {},
}) async {
  final payload = <String, dynamic>{
    'manifest_version': 2,
    'windows_update_enabled': true,
    'version': '1.6.0',
    'build_number': 500,
    'download_url':
        'https://releases.unboundchat.net/v1.6.0/UnboundChat-Setup.exe',
    'release_notes': 'Security update',
    'release_date': '2026-07-19T12:00:00Z',
    'min_version': null,
    'file_size': 4,
    'installer_sha256': 'a' * 64,
    'authenticode_publisher': 'CN=UnboundChat Test Publisher',
    'android_version': '1.6.0',
    'android_build_number': 500,
    'android_min_version': null,
    ...payloadOverrides,
  };
  final payloadBytes = utf8.encode(jsonEncode(payload));
  final seed = List<int>.generate(32, (index) => index);
  final algorithm = Ed25519();
  final keyPair = await algorithm.newKeyPairFromSeed(seed);
  try {
    final publicKey = await keyPair.extractPublicKey();
    final signature = await algorithm.sign(payloadBytes, keyPair: keyPair);
    return _SignedFixture(
      verifier: UpdateManifestVerifier.fromBase64Url(_encode(publicKey.bytes)),
      manifest: {
        ...payload,
        'signature_algorithm': 'Ed25519',
        'signed_payload': _encode(payloadBytes),
        'signature': _encode(signature.bytes),
      },
    );
  } finally {
    keyPair.destroy();
  }
}

String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

List<int> _decode(String value) => base64Url.decode(base64Url.normalize(value));

class _SignedFixture {
  const _SignedFixture({required this.verifier, required this.manifest});

  final UpdateManifestVerifier verifier;
  final Map<String, dynamic> manifest;
}
