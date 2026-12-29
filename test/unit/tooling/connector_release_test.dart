// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../../tool/connector_release.dart';

void main() {
  late Directory root;
  late String key;
  late String fixturePin;
  late Directory stage;

  Future<void> openssl(List<String> args) async {
    final result = await Process.run('openssl', args);
    expect(result.exitCode, 0, reason: 'throwaway key operation');
  }

  Future<void> receipts(String version, {bool embedVersion = true}) async {
    final rows = <Map<String, String>>[];
    for (final name in connectorArtifacts) {
      final file = File(p.join(root.path, 'connector/packaging/dist', name));
      if (embedVersion) {
        final contents = await file.readAsString();
        await file.writeAsString(
          '#!/bin/sh\n'
          'if [ "\$1" = --version ]; then echo "unbound-connector $version"; exit; fi\n'
          '${contents.replaceFirst('#!/bin/sh\n', '')}',
        );
      }
      expect((await Process.run('chmod', ['0755', file.path])).exitCode, 0);
      rows.add({
        'name': name,
        'architecture': name.replaceFirst('unbound-connector-', ''),
        'version': version,
        'sourceRevision': await connectorSourceRevision(root.path),
        'sha256': sha256.convert(await file.readAsBytes()).toString(),
      });
    }
    await File(
      p.join(root.path, 'connector/packaging/dist/build-receipts.json'),
    ).writeAsString(jsonEncode(rows));
  }

  setUp(() async {
    final fixtures = Directory('build/connector-release-tests');
    await fixtures.create(recursive: true);
    root = await fixtures.createTemp('case-');
    key = p.join(root.path, 'test-private.pem');
    await openssl(['genpkey', '-algorithm', 'ED25519', '-out', key]);
    final public = File(p.join(root.path, 'fixture-public.pem'));
    await openssl(['pkey', '-in', key, '-pubout', '-out', public.path]);
    fixturePin = await public.readAsString();
    await Directory(
      p.join(root.path, 'connector/packaging/dist'),
    ).create(recursive: true);
    await File(
      'connector/packaging/install.sh',
    ).copy(p.join(root.path, 'connector/packaging/install.sh'));
    await File(
      p.join(root.path, 'connector/package.json'),
    ).writeAsString('{"version":"0.1.0"}');
    for (final directory in ['connector/src', 'relay/src', 'protocol']) {
      await Directory(p.join(root.path, directory)).create(recursive: true);
    }
    for (final path in [
      'connector/bun.lock',
      'connector/tsconfig.json',
      'connector/packaging/build.sh',
    ]) {
      await File(p.join(root.path, path)).writeAsString('fixture');
    }
    for (final name in connectorArtifacts) {
      await File(
        p.join(root.path, 'connector/packaging/dist', name),
      ).writeAsString(
        '#!/bin/sh\nif [ -n "\$CONNECTOR_INSTALL_TARGET" ]; then mkdir -p "\$HOME/.local/bin"; cp "\$0" "\$CONNECTOR_INSTALL_TARGET"; fi\nprintf "fixture service: %s\\n" "\$*"\n',
      );
    }
    await receipts('0.1.0');
    stage = await stageConnectorRelease(
      root: root.path,
      version: '0.1.0',
      signingKeyFile: key,
      releasePublicKey: fixturePin,
    );
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'stages exact hashes, manifest fields and valid Ed25519 signatures',
    () async {
      final manifest =
          jsonDecode(
                await File(p.join(stage.path, 'manifest.json')).readAsString(),
              )
              as Map<String, dynamic>;
      expect(manifest.keys, [
        'version',
        'hermesMinVersion',
        'createdAt',
        'artifacts',
      ]);
      expect(manifest['version'], '0.1.0');
      expect(manifest['hermesMinVersion'], '0.22.2');
      expect(DateTime.parse(manifest['createdAt'] as String).isUtc, true);
      final rows = manifest['artifacts'] as List<dynamic>;
      for (var i = 0; i < connectorArtifacts.length; i++) {
        final bytes = await File(
          p.join(stage.path, connectorArtifacts[i]),
        ).readAsBytes();
        expect(rows[i], {
          'name': connectorArtifacts[i],
          'sha256': sha256.convert(bytes).toString(),
          'size': bytes.length,
        });
      }
      final latest = jsonDecode(
        await File(p.join(stage.path, 'latest.json')).readAsString(),
      );
      expect(latest['issuedAt'], manifest['createdAt']);
      expect(await File(p.join(stage.path, 'latest.json.sig')).length(), 64);
      final public = p.join(root.path, 'public.pem');
      await openssl(['pkey', '-in', key, '-pubout', '-out', public]);
      await verifyConnectorRelease(stage, publicKeyFile: public);
      final plan = await connectorUploadPlan(stage, publicKeyFile: public);
      expect(plan.split('\n').where((line) => line.isNotEmpty).length, 9);
      expect(plan, contains('--remote'));
      final lines = plan.trim().split('\n');
      expect(lines[lines.length - 2], contains('releases/latest.json.sig'));
      expect(lines[lines.length - 2], contains('no-cache'));
      expect(
        plan,
        contains('example-connector-releases/v0.1.0/manifest.json.sig'),
      );
      expect(
        plan.trim().split('\n').last,
        contains('example-connector-releases/latest.json'),
      );
    },
  );
  for (final name in [
    'unbound-connector-linux-x64',
    'manifest.json',
    'manifest.json.sig',
    'SHA256SUMS',
    'latest.json',
    'latest.json.sig',
  ]) {
    test('verify rejects changed $name', () async {
      await File(
        p.join(stage.path, name),
      ).writeAsString('tampered', mode: FileMode.append);
      await expectLater(verifyConnectorRelease(stage), throwsStateError);
    });
  }
  test('wrong trusted key and re-signed wrong version fail closed', () async {
    final other = p.join(root.path, 'other.pem');
    final public = p.join(root.path, 'other-public.pem');
    await openssl(['genpkey', '-algorithm', 'ED25519', '-out', other]);
    await openssl(['pkey', '-in', other, '-pubout', '-out', public]);
    await expectLater(
      verifyConnectorRelease(stage, publicKeyFile: public),
      throwsStateError,
    );
    final file = File(p.join(stage.path, 'manifest.json'));
    await file.writeAsString(
      (await file.readAsString()).replaceFirst('0.1.0', '9.9.9'),
    );
    await openssl([
      'pkeyutl',
      '-sign',
      '-rawin',
      '-inkey',
      key,
      '-in',
      file.path,
      '-out',
      '${file.path}.sig',
    ]);
    await expectLater(verifyConnectorRelease(stage), throwsStateError);
  });
  test(
    'unsigned stage cannot verify or print upload commands; no overwrite',
    () async {
      await expectLater(
        stageConnectorRelease(
          root: root.path,
          version: '0.1.0',
          signingKeyFile: key,
          releasePublicKey: fixturePin,
        ),
        throwsStateError,
      );
      await stage.delete(recursive: true);
      stage = await stageConnectorRelease(root: root.path, version: '0.1.0');
      await expectLater(verifyConnectorRelease(stage), throwsStateError);
      await expectLater(connectorUploadPlan(stage), throwsStateError);
    },
  );
  test(
    'release staging refuses a key different from the bundled pin',
    () async {
      await stage.delete(recursive: true);
      await expectLater(
        stageConnectorRelease(
          root: root.path,
          version: '0.1.0',
          signingKeyFile: key,
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'code',
            'release_key_pin_mismatch',
          ),
        ),
      );
    },
  );

  test('requires an Ed25519 signing key', () async {
    await stage.delete(recursive: true);
    final other = p.join(root.path, 'ec.pem');
    await openssl([
      'genpkey',
      '-algorithm',
      'EC',
      '-pkeyopt',
      'ec_paramgen_curve:P-256',
      '-out',
      other,
    ]);
    await expectLater(
      stageConnectorRelease(
        root: root.path,
        version: '0.1.0',
        signingKeyFile: other,
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'code',
          'ed25519_key_required',
        ),
      ),
    );
  });
  test(
    'verify rejects a signed manifest that the shell parser cannot read',
    () async {
      final file = File(p.join(stage.path, 'manifest.json'));
      final value = jsonDecode(await file.readAsString());
      await file.writeAsString(jsonEncode(value));
      await openssl([
        'pkeyutl',
        '-sign',
        '-rawin',
        '-inkey',
        key,
        '-in',
        file.path,
        '-out',
        '${file.path}.sig',
      ]);
      await expectLater(
        verifyConnectorRelease(stage),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'code',
            'noncanonical_manifest',
          ),
        ),
      );
    },
  );
  test('rejects traversal and a version different from the package', () async {
    for (final version in ['../../escape', '01.1.0', '0.1.1']) {
      await expectLater(
        stageConnectorRelease(root: root.path, version: version),
        throwsStateError,
      );
    }
  });

  for (final defect in [
    'version',
    'digest',
    'architecture',
    'source',
    'mixed_revision',
    'missing',
  ]) {
    test('staging rejects stale build evidence: $defect', () async {
      await stage.delete(recursive: true);
      final receipt = File(
        p.join(root.path, 'connector/packaging/dist/build-receipts.json'),
      );
      if (defect == 'version') {
        await File(
          p.join(root.path, 'connector/package.json'),
        ).writeAsString('{"version":"0.1.1"}');
      } else if (defect == 'digest') {
        await File(
          p.join(
            root.path,
            'connector/packaging/dist',
            connectorArtifacts.last,
          ),
        ).writeAsString('old executable');
      } else if (defect == 'architecture') {
        final rows = jsonDecode(await receipt.readAsString()) as List;
        rows.last['architecture'] = 'linux-x64';
        await receipt.writeAsString(jsonEncode(rows));
      } else if (defect == 'mixed_revision') {
        final rows = jsonDecode(await receipt.readAsString()) as List;
        rows.last['sourceRevision'] = '0' * 64;
        await receipt.writeAsString(jsonEncode(rows));
      } else if (defect == 'source') {
        await File(
          p.join(root.path, 'relay/src/shared.ts'),
        ).writeAsString('changed');
      } else {
        await receipt.delete();
      }
      await expectLater(
        stageConnectorRelease(
          root: root.path,
          version: defect == 'version' ? '0.1.1' : '0.1.0',
        ),
        throwsA(
          isA<StateError>().having((e) => e.message, 'code', switch (defect) {
            'version' || 'architecture' => 'build_receipt_mismatch',
            'digest' => 'build_digest_mismatch',
            'source' || 'mixed_revision' => 'build_source_mismatch',
            _ => 'missing_build_receipts',
          }),
        ),
      );
      expect(await stage.exists(), false);
    });
  }

  test(
    'staging rejects a native executable with a wrong embedded version',
    () async {
      await stage.delete(recursive: true);
      for (final name in connectorArtifacts) {
        await File(
          p.join(root.path, 'connector/packaging/dist', name),
        ).writeAsString('#!/bin/sh\necho "unbound-connector 9.9.9"\n');
      }
      await receipts('0.1.0', embedVersion: false);
      await expectLater(
        stageConnectorRelease(root: root.path, version: '0.1.0'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'code',
            'binary_version_mismatch',
          ),
        ),
      );
    },
    skip: !Platform.isLinux,
  );

  test('native version probe timeout remains unknown', () async {
    await stage.delete(recursive: true);
    for (final name in connectorArtifacts) {
      await File(
        p.join(root.path, 'connector/packaging/dist', name),
      ).writeAsString('#!/bin/sh\nexec sleep 30\n');
    }
    await receipts('0.1.0', embedVersion: false);
    await expectLater(
      stageConnectorRelease(root: root.path, version: '0.1.0'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'code',
          'binary_version_timed_out',
        ),
      ),
    );
  }, testOn: 'linux');

  test(
    'verification checks native version even with signed matching receipts',
    () async {
      final receipt = File(p.join(stage.path, 'build-receipts.json'));
      final rows = jsonDecode(await receipt.readAsString()) as List;
      for (var i = 0; i < connectorArtifacts.length; i++) {
        final file = File(p.join(stage.path, connectorArtifacts[i]));
        await file.writeAsString('#!/bin/sh\necho "unbound-connector 9.9.9"\n');
        rows[i]['sha256'] = sha256.convert(await file.readAsBytes()).toString();
      }
      await receipt.writeAsString(jsonEncode(rows));
      await openssl([
        'pkeyutl',
        '-sign',
        '-rawin',
        '-inkey',
        key,
        '-in',
        receipt.path,
        '-out',
        '${receipt.path}.sig',
      ]);
      await expectLater(
        verifyConnectorRelease(stage),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'code',
            'binary_version_mismatch',
          ),
        ),
      );
    },
    testOn: 'linux',
  );

  for (final outcome in ['ok', 'failed', 'changed']) {
    test('build receipts require fresh stable builds: $outcome', () async {
      await File(
        p.join(root.path, 'connector/packaging/build.sh'),
      ).writeAsString(
        r'''#!/bin/sh
set -eu
artifact="connector/packaging/dist/unbound-connector-$2"
# The release wrapper must remove any previous binary before invoking us.
[ ! -e "$artifact" ] || exit 9
cat > "$artifact" <<'BINARY'
#!/bin/sh
echo 'unbound-connector 0.1.0'
BINARY
chmod 0755 "$artifact"
''' +
            (outcome == 'failed'
                ? 'exit 3\n'
                : outcome == 'changed'
                ? 'echo changed >> connector/src/changed.ts\n'
                : ''),
      );
      if (outcome == 'ok') {
        await buildConnectorRelease(root.path);
        await stage.delete(recursive: true);
        stage = await stageConnectorRelease(
          root: root.path,
          version: '0.1.0',
          signingKeyFile: key,
          releasePublicKey: fixturePin,
        );
        await verifyConnectorRelease(stage);
      } else {
        await expectLater(buildConnectorRelease(root.path), throwsStateError);
        expect(
          await File(
            p.join(root.path, 'connector/packaging/dist/build-receipts.json'),
          ).exists(),
          false,
        );
      }
    });
  }

  test('verification authenticates local build receipts', () async {
    await File(p.join(stage.path, 'build-receipts.json')).writeAsString('[]');
    await expectLater(verifyConnectorRelease(stage), throwsStateError);
    await expectLater(connectorUploadPlan(stage), throwsStateError);
  });

  Future<ProcessResult> install({
    List<String> args = const [],
    Map<String, String> env = const {},
  }) {
    return Process.run(
      'sh',
      [p.join(stage.path, 'install.sh'), '--user', ...args],
      environment: {
        'HOME': p.absolute(root.path, 'home'),
        'TMPDIR': p.absolute(root.path),
        'CONNECTOR_RELEASE_BASE_URL': Uri.directory(
          p.absolute(stage.parent.path),
        ).toString(),
        ...env,
      },
    );
  }

  test(
    'installer verifies local files, installs and keeps service install args',
    () async {
      final result = await install();
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('fixture service: install --user'));
      final floor = jsonDecode(
        await File(
          p.join(
            root.path,
            'home/.local/bin/unbound-connector.release-latest.json',
          ),
        ).readAsString(),
      );
      final latest = jsonDecode(
        await File(p.join(stage.path, 'latest.json')).readAsString(),
      );
      expect(floor, latest);
      expect(
        await File(
          p.join(root.path, 'home/.local/bin/unbound-connector'),
        ).exists(),
        true,
      );
    },
  );
  for (final name in [
    'unbound-connector-linux-${Platform.version.contains('arm64') ? 'arm64' : 'x64'}',
    'manifest.json',
    'manifest.json.sig',
  ]) {
    test('installer fails closed on changed $name', () async {
      await File(
        p.join(stage.path, name),
      ).writeAsString('tampered', mode: FileMode.append);
      final result = await install();
      expect(result.exitCode, isNot(0));
      expect(
        result.stderr,
        contains(
          name.startsWith('unbound-') ? 'Checksum mismatch' : 'signature',
        ),
      );
      expect(
        await Directory(p.join(root.path, 'home/.local/bin')).exists(),
        false,
      );
    });
  }
  test(
    'verified installer forwards --pair privately to the signed binary',
    () async {
      await stage.delete(recursive: true);
      for (final name in connectorArtifacts) {
        await File(
          p.join(root.path, 'connector/packaging/dist', name),
        ).writeAsString(r'''#!/bin/sh
set -eu
[ "$#" -eq 4 ] && [ "$1" = install ] && [ "$2" = --user ] &&
  [ "$3" = --code ] && [ "$4" = synthetic-manual-code ]
printf 'manual args accepted\n'
''');
      }
      await receipts('0.1.0');
      stage = await stageConnectorRelease(
        root: root.path,
        version: '0.1.0',
        signingKeyFile: key,
        releasePublicKey: fixturePin,
      );
      final result = await install(args: ['--pair', 'synthetic-manual-code']);
      expect(result.exitCode, 0);
      expect(result.stdout, contains('manual args accepted'));
      expect(
        '${result.stdout}${result.stderr}',
        isNot(contains('synthetic-manual-code')),
      );
    },
  );
  test('fresh 0.2.19 install supports the parser before --check', () async {
    await File(
      p.join(root.path, 'connector/package.json'),
    ).writeAsString('{"version":"0.2.19"}');
    for (final name in connectorArtifacts) {
      await File(
        p.join(root.path, 'connector/packaging/dist', name),
      ).writeAsString(r'''#!/bin/sh
for arg do [ "$arg" != --check ] || exit 2; done
[ "$1" = install ] && [ "$2" = --user ] || exit 2
[ -x "$HOME/.local/bin/unbound-connector" ] || exit 3
echo old-parser-installed
''');
    }
    await receipts('0.2.19');
    stage = await stageConnectorRelease(
      root: root.path,
      version: '0.2.19',
      signingKeyFile: key,
      releasePublicKey: fixturePin,
    );
    final result = await install(args: ['--version', '0.2.19']);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stdout, contains('old-parser-installed'));
  });

  test(
    'arm64 selection verifies that binary and ignores the x64 build',
    () async {
      final bin = Directory(p.join(root.path, 'arm64-path'));
      await bin.create();
      final uname = File(p.join(bin.path, 'uname'));
      await uname.writeAsString(
        '#!/bin/sh\nif [ "\$1" = "-m" ]; then echo aarch64; else echo Linux; fi\n',
      );
      expect((await Process.run('chmod', ['0755', uname.path])).exitCode, 0);
      final path = '${p.absolute(bin.path)}:${Platform.environment['PATH']}';
      await File(
        p.join(stage.path, 'unbound-connector-linux-x64'),
      ).writeAsString('ignored tampered x64');
      expect((await install(env: {'PATH': path})).exitCode, 0);
      await File(
        p.join(stage.path, 'unbound-connector-linux-arm64'),
      ).writeAsString('tampered arm64');
      final result = await install(env: {'PATH': path});
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('Checksum mismatch'));
    },
  );
  test('installer rejects a manifest signed by another key', () async {
    final other = p.join(root.path, 'other.pem');
    await openssl(['genpkey', '-algorithm', 'ED25519', '-out', other]);
    await openssl([
      'pkeyutl',
      '-sign',
      '-rawin',
      '-inkey',
      other,
      '-in',
      p.join(stage.path, 'manifest.json'),
      '-out',
      p.join(stage.path, 'manifest.json.sig'),
    ]);
    final result = await install();
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('signature'));
  });
  test('installer rejects signed wrong version before download', () async {
    final manifest = File(p.join(stage.path, 'manifest.json'));
    await manifest.writeAsString(
      (await manifest.readAsString()).replaceFirst('0.1.0', '9.9.9'),
    );
    await openssl([
      'pkeyutl',
      '-sign',
      '-rawin',
      '-inkey',
      key,
      '-in',
      manifest.path,
      '-out',
      '${manifest.path}.sig',
    ]);
    final result = await install();
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('version'));
  });
  test('missing signature preserves the installed binary', () async {
    final old = File(p.join(root.path, 'home/.local/bin/unbound-connector'));
    await old.parent.create(recursive: true);
    await old.writeAsString('old executable');
    await File(p.join(stage.path, 'manifest.json.sig')).delete();
    final result = await install();
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('Release download failed'));
    expect(await old.readAsString(), 'old executable');
  });
  test('stamped default and --version select the requested release', () async {
    await File(
      p.join(root.path, 'connector/package.json'),
    ).writeAsString('{"version":"1.2.3"}');
    await receipts('1.2.3');
    stage = await stageConnectorRelease(
      root: root.path,
      version: '1.2.3',
      signingKeyFile: key,
      releasePublicKey: fixturePin,
    );
    expect((await install()).exitCode, 0);
    expect((await install(args: ['--version', '0.1.0'])).exitCode, 0);
  });
  test('OpenSSL without rawin support fails before any download', () async {
    final bin = Directory(p.join(root.path, 'old-openssl-path'));
    await bin.create();
    final shim = File(p.join(bin.path, 'openssl'));
    await shim.writeAsString(
      '#!/bin/sh\necho "pkeyutl without raw input support" >&2\n',
    );
    expect((await Process.run('chmod', ['0755', shim.path])).exitCode, 0);
    final result = await install(
      env: {'PATH': '${p.absolute(bin.path)}:${Platform.environment['PATH']}'},
    );
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('rawin support is missing'));
    expect(await Directory(p.join(root.path, 'home')).exists(), false);
  });
  test('missing openssl fails clearly with PATH override', () async {
    final bin = Directory(p.join(root.path, 'path'));
    await bin.create();
    final uname = await Process.run('which', ['uname']);
    await Link(
      p.join(bin.path, 'uname'),
    ).create((uname.stdout as String).trim());
    final result = await Process.run(
      '/bin/sh',
      [p.join(stage.path, 'install.sh'), '--user'],
      environment: {'PATH': p.absolute(bin.path)},
    );
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('Install OpenSSL'));
  });
  test(
    'dry run does not download, verify, install or start a service',
    () async {
      final result = await install(
        args: ['--dry-run'],
        env: {'CONNECTOR_RELEASE_BASE_URL': 'file:///missing'},
      );
      expect(result.exitCode, 0);
      expect(result.stdout, contains('DRY RUN'));
      expect(await Directory(p.join(root.path, 'home')).exists(), false);
    },
  );
}
