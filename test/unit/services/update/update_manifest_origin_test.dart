// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/update/update_info.dart';

void main() {
  test('explicit release origin validates both signed download URIs', () async {
    const origin = 'https://release-origin.example.invalid';
    const android = '$origin/v1.5.1/android/UnboundChat-1.5.1+3-direct.apk';
    const installer =
        '$origin/v1.5.1/windows/UnboundChat-1.5.1+3-direct-Setup.exe';
    final digest = '0' * 64;
    final payload = {
      'manifest_version': 2,
      'version': '1.5.1',
      'build_number': 3,
      'windows_update_enabled': true,
      'download_url': installer,
      'file_size': 10,
      'installer_sha256': digest,
      'authenticode_publisher': 'Test Publisher',
      'android_version': '1.5.1',
      'android_build_number': 3,
      'android_download_url': android,
      'android_file_size': 20,
      'android_sha256': digest,
    };
    final algorithm = Ed25519();
    final keyPair = await algorithm.newKeyPair();
    addTearDown(keyPair.destroy);
    final bytes = utf8.encode(jsonEncode(payload));
    final signature = await algorithm.sign(bytes, keyPair: keyPair);
    final key = _encode((await keyPair.extractPublicKey()).bytes);
    final manifest = {
      'signature_algorithm': 'Ed25519',
      'signed_payload': _encode(bytes),
      'signature': _encode(signature.bytes),
    };
    final result = await UpdateManifestVerifier.fromBase64Url(
      key,
      releaseOrigin: origin,
    ).verifyAndParse(manifest);
    expect(result.androidDownloadUrl, android);
    expect(result.downloadUrl, installer);
    await expectLater(
      UpdateManifestVerifier.fromBase64Url(key).verifyAndParse(manifest),
      throwsA(
        isA<UpdateManifestException>().having(
          (error) => error.code,
          'code',
          'update_download_origin_invalid',
        ),
      ),
    );
  });

  test('lib has no call sites overriding the manifest release origin', () {
    final visitor = _ReleaseOriginArguments();
    for (final file
        in Directory('lib')
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))) {
      visitor.path = file.path;
      parseFile(
        path: file.absolute.path,
        featureSet: FeatureSet.latestLanguageVersion(),
        throwIfDiagnostics: false,
      ).unit.accept(visitor);
    }
    expect(visitor.calls, isEmpty);
  });
}

String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

class _ReleaseOriginArguments extends RecursiveAstVisitor<void> {
  final calls = <String>[];
  late String path;

  @override
  void visitNamedExpression(NamedExpression node) {
    if (node.name.label.name == 'releaseOrigin') {
      calls.add('$path:${node.offset}');
    }
    super.visitNamedExpression(node);
  }
}
