// SPDX-License-Identifier: MIT
/// Builds, stages, verifies and prints upload commands for connector releases.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'package:unboundchat/core/config/connector_release_public_key.dart';

const connectorArtifacts = [
  'unbound-connector-linux-x64',
  'unbound-connector-linux-arm64',
];
const _keyMarker = '@CONNECTOR_RELEASE_PUBLIC_KEY@';
const _versionPattern = r'(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)';
const _usage = '''Usage: dart tool/connector_release.dart <command> [options]
  build
  stage --version X.Y.Z [--hermes-min-version X.Y.Z]
  verify --version X.Y.Z [--public-key-file PATH]
  upload-plan --version X.Y.Z [--public-key-file PATH]

Outputs: build/connector-release/vX.Y.Z/
Signing: CONNECTOR_RELEASE_SIGNING_KEY_FILE (Ed25519 private PEM).
No key: stage writes unsigned files; verify and upload-plan refuse them.
verify uses the staged installer's pin; --public-key-file also checks that pin
against an independently trusted public PEM. Review its fingerprint before use.
upload-plan only prints commands. Run them from website/ after review.
''';

bool _version(String value) => RegExp('^$_versionPattern\$').hasMatch(value);

void _require(bool condition, String code) {
  if (!condition) throw StateError(code);
}

Future<void> _openssl(List<String> arguments) async {
  final result = await Process.run('openssl', arguments);
  _require(result.exitCode == 0, 'openssl_failed');
}

void _ed25519(String pem) {
  final der = base64Decode(
    pem.split('\n').where((line) => !line.startsWith('-----')).join(),
  );
  const header = [48, 42, 48, 5, 6, 3, 43, 101, 112, 3, 33, 0];
  _require(
    der.length == 44 &&
        List.generate(
          header.length,
          (i) => der[i] == header[i],
        ).every((v) => v),
    'ed25519_key_required',
  );
}

/// Embeds the same trust anchor bundled into one-click cloud-init.
String pinConnectorInstaller(
  String installer, {
  String publicKey = connectorReleasePublicKeyPem,
}) {
  _ed25519(publicKey);
  _require(installer.contains(_keyMarker), 'installer_key_marker');
  return installer.replaceFirst(_keyMarker, publicKey.trim());
}

String _manifest(
  String version,
  String hermes,
  String createdAt,
  List<dynamic> rows,
) =>
    '{\n'
    '  "version": ${jsonEncode(version)},\n'
    '  "hermesMinVersion": ${jsonEncode(hermes)},\n'
    '  "createdAt": ${jsonEncode(createdAt)},\n'
    '  "artifacts": [\n'
    '    ${rows.map(jsonEncode).join(',\n    ')}\n'
    '  ]\n}\n';

Future<String> _digest(File file) async =>
    (await sha256.bind(file.openRead()).single).toString();

// Receipts are local release evidence, separate from the frozen wire manifest.
const _receiptName = 'build-receipts.json';

/// Content-addressed source revision includes shared code compiled by Bun.
/// This also detects uncommitted edits without relying on Git availability.
Future<String> connectorSourceRevision(String root) async {
  final paths = <String>[
    'connector/package.json',
    'connector/bun.lock',
    'connector/tsconfig.json',
    'connector/packaging/build.sh',
  ];
  for (final directory in ['connector/src', 'relay/src', 'protocol']) {
    paths.addAll(
      await Directory(p.join(root, directory))
          .list(recursive: true, followLinks: false)
          .where((entry) => entry is File)
          .map(
            (entry) => p.relative(entry.path, from: root).replaceAll(r'\', '/'),
          )
          .toList(),
    );
  }
  paths.sort();
  final rows = <List<String>>[];
  for (final path in paths) {
    rows.add([path, await _digest(File(p.join(root, path)))]);
  }
  return sha256.convert(utf8.encode(jsonEncode(rows))).toString();
}

Future<void> _nativeVersion(File file, String name, String version) async {
  final native = switch (Abi.current()) {
    Abi.linuxX64 => 'unbound-connector-linux-x64',
    Abi.linuxArm64 => 'unbound-connector-linux-arm64',
    _ => null,
  };
  // Cross-compiled artifacts rely on build evidence.
  if (name != native) return;
  final process = await Process.start(p.absolute(file.path), ['--version']);
  try {
    final result = await Future.wait<Object?>([
      process.exitCode,
      process.stdout.transform(const Utf8Decoder(allowMalformed: true)).join(),
      process.stderr.drain<void>(),
    ]).timeout(const Duration(seconds: 10));
    _require(
      result[0] == 0 &&
          (result[1] as String).trim() == 'unbound-connector $version',
      'binary_version_mismatch',
    );
  } on TimeoutException {
    throw StateError('binary_version_timed_out');
  } finally {
    process.kill();
  }
}

Future<void> _verifyBuildReceipts(
  Directory directory,
  String version, {
  String? sourceRevision,
}) async {
  final receipt = File(p.join(directory.path, _receiptName));
  _require(await receipt.exists(), 'missing_build_receipts');
  final receipts = jsonDecode(await receipt.readAsString());
  _require(receipts is List && receipts.length == 2, 'invalid_build_receipts');
  String? revision;
  for (var i = 0; i < connectorArtifacts.length; i++) {
    final row = receipts[i];
    final name = connectorArtifacts[i];
    final file = File(p.join(directory.path, name));
    _require(
      row is Map &&
          row.length == 5 &&
          row['name'] == name &&
          row['architecture'] == name.replaceFirst('unbound-connector-', '') &&
          row['version'] == version &&
          row['sourceRevision'] is String &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(row['sourceRevision'] as String),
      'build_receipt_mismatch',
    );
    revision ??= row['sourceRevision'] as String;
    _require(
      row['sourceRevision'] == revision &&
          (sourceRevision == null || revision == sourceRevision),
      'build_source_mismatch',
    );
    _require(await file.length() > 0, 'empty_artifact');
    _require(row['sha256'] == await _digest(file), 'build_digest_mismatch');
    await _nativeVersion(file, name, version);
  }
}

/// Only a fresh successful build can produce release receipts.
Future<void> buildConnectorRelease(String root) async {
  final revision = await connectorSourceRevision(root);
  final package = jsonDecode(
    await File(p.join(root, 'connector/package.json')).readAsString(),
  );
  final version = package['version'] as String;
  _require(_version(version), 'invalid_version');
  final dist = Directory(p.join(root, 'connector/packaging/dist'));
  await dist.create(recursive: true);
  final receipt = File(p.join(dist.path, _receiptName));
  if (await receipt.exists()) await receipt.delete();
  final rows = <Map<String, String>>[];
  for (final name in connectorArtifacts) {
    final file = File(p.join(dist.path, name));
    if (await file.exists()) await file.delete();
    final architecture = name.replaceFirst('unbound-connector-', '');
    final process = await Process.start(
      'bash',
      ['connector/packaging/build.sh', '--target', architecture],
      workingDirectory: root,
      mode: ProcessStartMode.inheritStdio,
    );
    _require(await process.exitCode == 0, 'build_failed');
    _require(await file.length() > 0, 'empty_artifact');
    await _nativeVersion(file, name, version);
    rows.add({
      'name': name,
      'architecture': architecture,
      'version': version,
      'sourceRevision': revision,
      'sha256': await _digest(file),
    });
  }
  _require(
    await connectorSourceRevision(root) == revision,
    'build_source_changed',
  );
  await receipt.writeAsString('${jsonEncode(rows)}\n');
}

/// Stages only the two Linux builds, refusing to overwrite an existing release.
Future<Directory> stageConnectorRelease({
  required String root,
  required String version,
  String hermesMinVersion = '0.22.2',
  String? signingKeyFile,
  // Offline fixtures use throwaway keys. The CLI always uses the shared pin.
  String releasePublicKey = connectorReleasePublicKeyPem,
}) async {
  _require(_version(version) && _version(hermesMinVersion), 'invalid_version');
  final package =
      jsonDecode(
            await File(p.join(root, 'connector/package.json')).readAsString(),
          )
          as Map<String, dynamic>;
  _require(package['version'] == version, 'package_version_mismatch');
  final stage = Directory(p.join(root, 'build/connector-release/v$version'));
  _require(!await stage.exists(), 'stage_exists');
  final dist = Directory(p.join(root, 'connector/packaging/dist'));
  await _verifyBuildReceipts(
    dist,
    version,
    sourceRevision: await connectorSourceRevision(root),
  );
  await stage.create(recursive: true);
  final rows = <Map<String, Object>>[];
  for (final name in connectorArtifacts) {
    final file = await File(
      p.join(root, 'connector/packaging/dist', name),
    ).copy(p.join(stage.path, name));
    rows.add({
      'name': name,
      'sha256': await _digest(file),
      'size': await file.length(),
    });
  }
  await File(
    p.join(dist.path, _receiptName),
  ).copy(p.join(stage.path, _receiptName));
  // Validate the copied bytes too, before any signature is produced.
  await _verifyBuildReceipts(
    stage,
    version,
    sourceRevision: await connectorSourceRevision(root),
  );
  // This canonical layout is also read by the installer's POSIX awk parser.
  final issuedAt = DateTime.now().toUtc().toIso8601String();
  final manifest = _manifest(version, hermesMinVersion, issuedAt, rows);
  await File(p.join(stage.path, 'manifest.json')).writeAsString(manifest);
  await File(p.join(stage.path, 'SHA256SUMS')).writeAsString(
    rows.map((row) => '${row['sha256']}  ${row['name']}\n').join(),
  );
  await File(p.join(stage.path, 'latest.json')).writeAsString(
    '${jsonEncode({'version': version, 'issuedAt': issuedAt})}\n',
  );
  var installer = await File(
    p.join(root, 'connector/packaging/install.sh'),
  ).readAsString();
  _require(installer.contains('version=0.1.0'), 'installer_version_marker');
  installer = installer.replaceFirst('version=0.1.0', 'version=$version');
  if (signingKeyFile != null) {
    final public = File(p.join(stage.path, '.public-key.pem'));
    try {
      await _openssl([
        'pkey',
        '-in',
        signingKeyFile,
        '-pubout',
        '-out',
        public.path,
      ]);
      final pem = await public.readAsString();
      _ed25519(pem);
      _require(
        pem.trim() == releasePublicKey.trim(),
        'release_key_pin_mismatch',
      );
      installer = pinConnectorInstaller(installer, publicKey: releasePublicKey);
      for (final name in [
        'manifest.json',
        'SHA256SUMS',
        'latest.json',
        _receiptName,
      ]) {
        await _openssl([
          'pkeyutl',
          '-sign',
          '-rawin',
          '-inkey',
          signingKeyFile,
          '-in',
          p.join(stage.path, name),
          '-out',
          p.join(stage.path, '$name.sig'),
        ]);
      }
    } finally {
      if (await public.exists()) await public.delete();
    }
  }
  await File(p.join(stage.path, 'install.sh')).writeAsString(installer);
  return stage;
}

/// Verifies the signature before decoding metadata or trusting any hash.
Future<void> verifyConnectorRelease(
  Directory stage, {
  String? publicKeyFile,
}) async {
  final version = p.basename(stage.path).replaceFirst(RegExp('^v'), '');
  _require(_version(version), 'invalid_version');
  final installer = await File(p.join(stage.path, 'install.sh')).readAsString();
  final pem = RegExp(
    r'-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=\n]+\n-----END PUBLIC KEY-----',
  ).firstMatch(installer)?.group(0);
  _require(pem != null, 'missing_pinned_key');
  _ed25519(pem!);
  // Use a unique local scratch directory; never copy private keys here.
  final scratch = await stage.createTemp('.verify-');
  try {
    final key = File(p.join(scratch.path, 'public.pem'));
    await key.writeAsString('$pem\n');
    if (publicKeyFile != null) {
      final trusted = File(p.join(scratch.path, 'trusted.der'));
      final pinned = File(p.join(scratch.path, 'pinned.der'));
      await _openssl([
        'pkey',
        '-pubin',
        '-in',
        publicKeyFile,
        '-outform',
        'DER',
        '-out',
        trusted.path,
      ]);
      await _openssl([
        'pkey',
        '-pubin',
        '-in',
        key.path,
        '-outform',
        'DER',
        '-out',
        pinned.path,
      ]);
      _require(
        await _digest(trusted) == await _digest(pinned),
        'pinned_key_mismatch',
      );
    }
    for (final name in [
      'manifest.json',
      'SHA256SUMS',
      'latest.json',
      _receiptName,
    ]) {
      await _openssl([
        'pkeyutl',
        '-verify',
        '-pubin',
        '-rawin',
        '-inkey',
        key.path,
        '-in',
        p.join(stage.path, name),
        '-sigfile',
        p.join(stage.path, '$name.sig'),
      ]);
    }
    await _verifyBuildReceipts(stage, version);
    final manifest =
        jsonDecode(
              await File(p.join(stage.path, 'manifest.json')).readAsString(),
            )
            as Map<String, dynamic>;
    _require(
      manifest.keys.toSet().containsAll({
            'version',
            'hermesMinVersion',
            'createdAt',
            'artifacts',
          }) &&
          manifest.length == 4,
      'invalid_manifest',
    );
    _require(manifest['version'] == version, 'manifest_version_mismatch');
    _require(
      _version(manifest['hermesMinVersion'] as String),
      'invalid_hermes_version',
    );
    _require(
      DateTime.parse(
            manifest['createdAt'] as String,
          ).toUtc().toIso8601String() ==
          manifest['createdAt'],
      'invalid_created_at',
    );
    final rows = manifest['artifacts'] as List<dynamic>;
    _require(
      await File(p.join(stage.path, 'manifest.json')).readAsString() ==
          _manifest(
            version,
            manifest['hermesMinVersion'] as String,
            manifest['createdAt'] as String,
            rows
                .map(
                  (dynamic row) => <String, dynamic>{
                    'name': row['name'],
                    'sha256': row['sha256'],
                    'size': row['size'],
                  },
                )
                .toList(),
          ),
      'noncanonical_manifest',
    );
    _require(rows.length == connectorArtifacts.length, 'invalid_artifacts');
    final sums = StringBuffer();
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i] as Map<String, dynamic>;
      final name = connectorArtifacts[i];
      final file = File(p.join(stage.path, name));
      _require(row.length == 3 && row['name'] == name, 'invalid_artifact');
      _require(
        row['size'] is int &&
            row['size'] > 0 &&
            row['size'] == await file.length(),
        'size_mismatch',
      );
      _require(row['sha256'] == await _digest(file), 'checksum_mismatch');
      sums.writeln('${row['sha256']}  $name');
    }
    _require(
      await File(p.join(stage.path, 'SHA256SUMS')).readAsString() ==
          sums.toString(),
      'checksums_mismatch',
    );
    final latest = jsonDecode(
      await File(p.join(stage.path, 'latest.json')).readAsString(),
    );
    _require(
      latest['version'] == version &&
          latest.length == 2 &&
          latest['issuedAt'] == manifest['createdAt'],
      'latest_mismatch',
    );
    _require(
      installer.contains('\nversion=$version\n'),
      'installer_version_mismatch',
    );
  } finally {
    await scratch.delete(recursive: true);
  }
}

String _quote(String value) => "'${value.replaceAll("'", "'\\''")}'";

/// Prints a plan only after local verification; latest pointers are uploaded last.
Future<String> connectorUploadPlan(
  Directory stage, {
  String? publicKeyFile,
}) async {
  await verifyConnectorRelease(stage, publicKeyFile: publicKeyFile);
  final versionPath = p.basename(stage.path);
  final commands = <String>[];
  for (final name in [
    ...connectorArtifacts,
    'SHA256SUMS',
    'SHA256SUMS.sig',
    'manifest.json',
    'manifest.json.sig',
    'install.sh',
    'latest.json.sig',
    'latest.json',
  ]) {
    final mutable = name == 'install.sh' || name.startsWith('latest.json');
    final key = mutable ? name : '$versionPath/$name';
    final type = name == 'install.sh'
        ? 'text/x-shellscript'
        : name.endsWith('.json')
        ? 'application/json'
        : name == 'SHA256SUMS'
        ? 'text/plain'
        : 'application/octet-stream';
    commands.add(
      'bunx --no-install wrangler r2 object put '
      '${_quote('example-connector-releases/$key')} --remote '
      '--file ${_quote(p.absolute(stage.path, name))} '
      '--content-type ${_quote(type)} --cache-control '
      '${_quote(mutable ? 'no-cache' : 'public, max-age=31536000, immutable')}',
    );
  }
  return '${commands.join('\n')}\n';
}

Future<void> main(List<String> args) async {
  try {
    if (args.length == 1 && args.single == '--help') {
      stdout.write(_usage);
      return;
    }
    _require(args.isNotEmpty, 'usage');
    final command = args.first;
    _require(
      {'build', 'stage', 'verify', 'upload-plan'}.contains(command),
      'usage',
    );
    final options = <String, String>{};
    for (var i = 1; i < args.length; i += 2) {
      _require(
        i + 1 < args.length &&
            {
              '--version',
              '--hermes-min-version',
              '--public-key-file',
            }.contains(args[i]) &&
            !options.containsKey(args[i]),
        'usage',
      );
      options[args[i]] = args[i + 1];
    }
    if (command == 'build') {
      _require(options.isEmpty, 'usage');
      await buildConnectorRelease(Directory.current.path);
      stdout.writeln('connector-release: build ok');
      return;
    }
    final version = options['--version'];
    _require(version != null && _version(version), 'invalid_version');
    _require(
      command == 'stage'
          ? !options.containsKey('--public-key-file')
          : !options.containsKey('--hermes-min-version'),
      'usage',
    );
    final stage = Directory('build/connector-release/v$version');
    if (command == 'stage') {
      final key = Platform.environment['CONNECTOR_RELEASE_SIGNING_KEY_FILE'];
      await stageConnectorRelease(
        root: Directory.current.path,
        version: version!,
        hermesMinVersion: options['--hermes-min-version'] ?? '0.22.2',
        signingKeyFile: key,
      );
      stdout.writeln(
        'connector-release: stage ok (${key == null ? 'unsigned; cannot publish' : 'signed'})',
      );
    } else if (command == 'verify') {
      await verifyConnectorRelease(
        stage,
        publicKeyFile: options['--public-key-file'],
      );
      stdout.writeln('connector-release: verify ok');
    } else {
      stdout.write(
        await connectorUploadPlan(
          stage,
          publicKeyFile: options['--public-key-file'],
        ),
      );
    }
  } on Object catch (error) {
    // Tool errors expose stable codes, never key contents or process output.
    stderr.writeln(
      'connector-release: ${error is StateError ? error.message : error.runtimeType}',
    );
    exitCode = 1;
  }
}
