// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

const _privateKeyEnvironment = 'UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY';
const _keyPathEnvironment = 'UPDATE_MANIFEST_KEY_PATH';
const _configKey = 'UPDATE_MANIFEST_PRIVATE_KEY';
const _legacyKeyPath = 'scripts/.update-manifest-signing';

Future<void> main(List<String> arguments) async {
  try {
    if (arguments.length == 1 && arguments.single == 'public-key') {
      stdout.writeln(await _derivePublicKey());
      return;
    }
    if (arguments.length == 3 && arguments.first == 'generate-key') {
      if (arguments[1] != '--output') throw const FormatException();
      await _generateKey(arguments[2]);
      return;
    }
    if (arguments.length == 5 && arguments.first == 'sign') {
      if (arguments[1] != '--input' || arguments[3] != '--output') {
        throw const FormatException();
      }
      await _signManifest(arguments[2], arguments[4]);
      return;
    }
    if (arguments.length == 7 && arguments.first == 'verify') {
      if (arguments[1] != '--input' ||
          arguments[3] != '--version' ||
          arguments[5] != '--build') {
        throw const FormatException();
      }
      final expectedBuild = int.tryParse(arguments[6]);
      if (expectedBuild == null || expectedBuild <= 0) {
        throw const FormatException();
      }
      await _verifyManifest(
        arguments[2],
        expectedVersion: arguments[4],
        expectedBuild: expectedBuild,
      );
      return;
    }
    throw const FormatException();
  } on FormatException {
    stderr.writeln(
      'Usage:\n'
      '  dart run tool/sign_update_manifest.dart public-key\n'
      '  dart run tool/sign_update_manifest.dart generate-key '
      '--output <config-file>\n'
      '  dart run tool/sign_update_manifest.dart sign '
      '--input <payload.json> --output <manifest.json>\n'
      '  dart run tool/sign_update_manifest.dart verify '
      '--input <manifest.json> --version <semver> --build <number>\n'
      'Recommended local key path: '
      '<profile>/.config/unboundchat/update-manifest-signing',
    );
    exitCode = 64;
  } on Object catch (error) {
    stderr.writeln('Update manifest signing failed: ${error.runtimeType}');
    exitCode = 1;
  }
}

Future<void> _verifyManifest(
  String inputPath, {
  required String expectedVersion,
  required int expectedBuild,
}) async {
  final input = File(inputPath);
  if (!await input.exists()) throw StateError('manifest_missing');

  final Object? decodedRoot;
  try {
    decodedRoot = jsonDecode(await input.readAsString());
  } on FormatException {
    throw StateError('manifest_invalid');
  }
  if (decodedRoot is! Map) throw StateError('manifest_invalid');
  final root = Map<String, dynamic>.from(decodedRoot);
  if (root['signature_algorithm'] != 'Ed25519') {
    throw StateError('manifest_signature_algorithm_invalid');
  }
  final encodedPayload = root['signed_payload'];
  final encodedSignature = root['signature'];
  if (encodedPayload is! String || encodedSignature is! String) {
    throw StateError('manifest_signature_missing');
  }
  final payloadBytes = _decodeBase64Url(
    encodedPayload,
    failure: 'manifest_payload_invalid',
  );
  final signatureBytes = _decodeBase64Url(
    encodedSignature,
    failure: 'manifest_signature_invalid',
  );
  if (signatureBytes.length != 64) {
    throw StateError('manifest_signature_invalid');
  }

  final seed = _readPrivateSeed();
  final keyPair = await Ed25519().newKeyPairFromSeed(seed);
  try {
    final publicKey = await keyPair.extractPublicKey();
    final valid = await Ed25519().verify(
      payloadBytes,
      signature: Signature(signatureBytes, publicKey: publicKey),
    );
    if (!valid) throw StateError('manifest_signature_invalid');
  } finally {
    keyPair.destroy();
    seed.fillRange(0, seed.length, 0);
  }

  final Object? decodedPayload;
  try {
    decodedPayload = jsonDecode(
      utf8.decode(payloadBytes, allowMalformed: false),
    );
  } on FormatException {
    throw StateError('manifest_payload_invalid');
  }
  if (decodedPayload is! Map) throw StateError('manifest_payload_invalid');
  final payload = Map<String, dynamic>.from(decodedPayload);
  if (payload['version'] != expectedVersion ||
      payload['build_number'] != expectedBuild ||
      root['version'] != expectedVersion ||
      root['build_number'] != expectedBuild) {
    throw StateError('manifest_release_mismatch');
  }
  stdout.writeln('Manifest signature and release identity verified.');
}

Future<String> _derivePublicKey() async {
  final seed = _readPrivateSeed();
  final keyPair = await Ed25519().newKeyPairFromSeed(seed);
  try {
    final publicKey = await keyPair.extractPublicKey();
    return _encodeBase64Url(publicKey.bytes);
  } finally {
    keyPair.destroy();
    seed.fillRange(0, seed.length, 0);
  }
}

Future<void> _signManifest(String inputPath, String outputPath) async {
  final input = File(inputPath);
  if (!await input.exists()) throw StateError('manifest_payload_missing');

  final Object? decoded;
  try {
    decoded = jsonDecode(await input.readAsString());
  } on FormatException {
    throw StateError('manifest_payload_invalid');
  }
  if (decoded is! Map) throw StateError('manifest_payload_invalid');
  final payload = Map<String, dynamic>.from(decoded);
  if (payload['manifest_version'] != 2) {
    throw StateError('manifest_version_invalid');
  }

  final payloadBytes = utf8.encode(jsonEncode(payload));
  final seed = _readPrivateSeed();
  final keyPair = await Ed25519().newKeyPairFromSeed(seed);
  try {
    final signature = await Ed25519().sign(payloadBytes, keyPair: keyPair);
    final manifest = <String, dynamic>{
      ...payload,
      // Play builds parse the legacy unsigned shape, which requires a
      // top-level `download_url`; without it their update check fails and no
      // "Update available" appears. Signed clients read only
      // `signed_payload`, where a `download_url` would mean a Windows
      // artifact, so the legacy field stays outside the signature.
      if (payload['download_url'] == null &&
          payload['android_download_url'] is String)
        'download_url': payload['android_download_url'],
      'signature_algorithm': 'Ed25519',
      'signed_payload': _encodeBase64Url(payloadBytes),
      'signature': _encodeBase64Url(signature.bytes),
    };
    await File(outputPath).writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(manifest)}\n',
      flush: true,
    );
  } finally {
    keyPair.destroy();
    seed.fillRange(0, seed.length, 0);
  }
}

Future<void> _generateKey(String outputPath) async {
  final output = File(outputPath);
  if (await output.exists()) throw StateError('signing_key_already_exists');
  if (output.absolute.path == File(_legacyKeyPath).absolute.path) {
    stderr.writeln(
      'WARNING: $_legacyKeyPath is deprecated; store the key under '
      '<profile>/.config/unboundchat/update-manifest-signing instead.',
    );
  }

  // Exclusive creation rejects races and dangling symlinks without touching
  // an existing key. Only the empty file may exist before permissions settle.
  await output.create(exclusive: true);
  Uint8List? seed;
  var complete = false;
  try {
    if (!Platform.isWindows) {
      final chmod = await Process.run('chmod', ['600', output.absolute.path]);
      if (chmod.exitCode != 0) {
        throw StateError('signing_key_permissions_failed');
      }
    }
    final random = Random.secure();
    seed = Uint8List.fromList(
      List<int>.generate(32, (_) => random.nextInt(256), growable: false),
    );
    await output.writeAsString(
      '$_configKey=${_encodeBase64Url(seed)}\n',
      flush: true,
    );

    final keyPair = await Ed25519().newKeyPairFromSeed(seed);
    try {
      final publicKey = await keyPair.extractPublicKey();
      stdout.writeln(
        'Generated update manifest signing key at $outputPath.\n'
        'Public key: ${_encodeBase64Url(publicKey.bytes)}',
      );
    } finally {
      keyPair.destroy();
    }
    complete = true;
  } finally {
    seed?.fillRange(0, seed.length, 0);
    // Cleanup also covers a chmod launch exception and a partial write. The
    // CLI's reporting owner emits the failure type without the private seed.
    if (!complete) await output.delete();
  }
}

Uint8List _readPrivateSeed() {
  var encoded = Platform.environment[_privateKeyEnvironment];
  if (encoded == null || encoded.isEmpty) {
    encoded = _readConfiguredPrivateKey();
  }
  if (encoded.contains('=') || !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(encoded)) {
    throw StateError('signing_key_invalid');
  }

  final List<int> decoded;
  try {
    decoded = base64Url.decode(base64Url.normalize(encoded));
  } on FormatException {
    throw StateError('signing_key_invalid');
  }
  if (decoded.length != 32) throw StateError('signing_key_invalid');
  return Uint8List.fromList(decoded);
}

String _readConfiguredPrivateKey() {
  final keyFile = _resolveManifestKeyFile();
  if (keyFile == null || !keyFile.existsSync()) {
    throw StateError('signing_key_missing');
  }

  for (final line in keyFile.readAsLinesSync()) {
    final match = RegExp('^$_configKey=(.+)\$').firstMatch(line);
    if (match != null) return match.group(1)!.trim();
  }
  throw StateError('signing_key_missing');
}

File? _resolveManifestKeyFile() {
  final configuredPath = Platform.environment[_keyPathEnvironment];
  if (configuredPath != null && configuredPath.trim().isNotEmpty) {
    return File(configuredPath);
  }

  final profile = Platform.isWindows
      ? Platform.environment['USERPROFILE']
      : Platform.environment['HOME'];
  final defaultFile = profile == null || profile.isEmpty
      ? null
      : File('$profile/.config/unboundchat/update-manifest-signing');
  if (defaultFile != null && defaultFile.existsSync()) return defaultFile;

  final legacyFile = File(_legacyKeyPath);
  if (legacyFile.existsSync()) {
    stderr.writeln(
      'WARNING: $_legacyKeyPath is deprecated; move it to '
      '<profile>/.config/unboundchat/update-manifest-signing.',
    );
    return legacyFile;
  }
  return defaultFile;
}

Uint8List _decodeBase64Url(String encoded, {required String failure}) {
  if (encoded.isEmpty ||
      encoded.contains('=') ||
      !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(encoded)) {
    throw StateError(failure);
  }
  try {
    return Uint8List.fromList(base64Url.decode(base64Url.normalize(encoded)));
  } on FormatException {
    throw StateError(failure);
  }
}

String _encodeBase64Url(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');
