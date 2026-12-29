// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/build_linux.dart' as linux;
import '../../../tool/release_inputs.dart';
import '../../helpers/deployment_fixtures.dart';

typedef _Observer =
    void Function(List<String> command, Map<String, String> environment);

/// Runs a release Linux build against fixture inputs; no tool really runs.
/// The SDK (`sdk`) and the private pub cache (`pub-cache`) live inside the
/// project root, as the release pub cache does under build/release-inputs.
Future<List<List<String>>> _release(
  Directory root, {
  _Observer? observe,
}) async {
  void write(String name, String contents) {
    File('${root.path}/$name')
      ..createSync(recursive: true)
      ..writeAsStringSync(contents);
  }

  write('pubspec.yaml', 'version: 1.2.3+4');
  write(
    'config/production.json',
    jsonEncode(DeploymentFixtures.values('production')),
  );
  write('sdk/bin/flutter', 'fixture');
  write('sentry-cli', 'fixture');
  write(
    'scripts/.sentryconfig',
    'SENTRY_ORG=fixture\nSENTRY_PROJECT=fixture\nSENTRY_AUTH_TOKEN=fixture\n',
  );
  final commands = <List<String>>[];
  await linux.main(
    ['--release'],
    projectRoot: root.path,
    flutterSdk: '${root.path}/sdk',
    environment: {
      'UNBOUND_RELEASE_ORCHESTRATED': '1',
      'SENTRY_CLI': '${root.path}/sentry-cli',
      'GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID':
          '123456789-fixturedesktop.apps.googleusercontent.com',
    },
    releaseInputsPreparer: (root, sdk) async =>
        ReleaseInputs(cache: Directory('$root/pub-cache'), sdk: sdk),
    processRunner:
        (
          command,
          args, {
          required workingDirectory,
          required environment,
        }) async {
          commands.add([command, ...args]);
          observe?.call([command, ...args], environment);
          if (args.first == 'run' && args.contains('--obfuscate')) {
            write('build/symbols/linux/obfuscation-map.json', '{}');
            write('build/symbols/linux/app.symbols', 'symbols');
            Directory(
              '${root.path}/build/linux/x64/release/bundle',
            ).createSync(recursive: true);
          }
          if (args.contains('tool/linux_packaging/collect_libraries.py')) {
            Directory(args[args.indexOf('--output') + 1]).createSync();
          }
          return ProcessResult(0, 0, '', '');
        },
  );
  return commands;
}

void main() {
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('linux-fedora-release-');
  });
  tearDown(() => root.deleteSync(recursive: true));

  test(
    'release adds Fedora RPM inputs and keeps Ubuntu packaging argv',
    () async {
      String? rpmBundle;
      String? pending;
      final commands = await _release(
        root,
        observe: (command, environment) {
          final args = command.sublist(1);
          if (args.first == 'tool/linux_packaging/package.py' &&
              args.contains('--fedora-bundle')) {
            rpmBundle = args[args.indexOf('--fedora-bundle') + 1];
          }
          if (args.first == 'tool/linux_packaging/package.py' &&
              args.contains('--deb')) {
            pending = args[args.indexOf('--output') + 1];
            expect(environment['UNBOUND_LINUX_APPIMAGE_ONLY'], '1');
            expect(environment, isNot(contains('UNBOUND_LINUX_RPM_BUNDLE')));
          }
        },
      );

      expect(
        commands.firstWhere(
          (args) => args.contains('tool/linux/Containerfile.fedora'),
        ),
        contains('--http-proxy=false'),
      );

      final ubuntuBundle = '${root.path}/build/linux/x64/release/bundle';
      final deb = '$pending/UnboundChat-1.2.3+4-amd64.deb';
      final libraries = '$pending/appimage-libraries';
      expect(
        jsonEncode(
          commands
              .where(
                (args) =>
                    args.contains('tool/linux/package_deb.py') ||
                    args.contains(
                      'tool/linux_packaging/collect_libraries.py',
                    ) ||
                    (args.contains('tool/linux_packaging/package.py') &&
                        args.contains('--deb')),
              )
              .toList(),
        ),
        jsonEncode([
          [
            'python3',
            'tool/linux/package_deb.py',
            '--bundle',
            ubuntuBundle,
            '--output',
            deb,
          ],
          [
            'podman',
            'run',
            '--rm',
            '--pull=never',
            '--network=none',
            '--userns=keep-id',
            '--cpus=2',
            '--memory=2g',
            '-v',
            '${root.path}:${root.path}',
            '-v',
            '$pending:$pending',
            '-w',
            root.path,
            linux.defaultLinuxToolchainImage,
            'python3',
            'tool/linux_packaging/collect_libraries.py',
            '--bundle',
            ubuntuBundle,
            '--output',
            libraries,
          ],
          [
            'python3',
            'tool/linux_packaging/package.py',
            '--deb',
            deb,
            '--output',
            pending,
            '--libraries',
            libraries,
          ],
        ]),
      );
      expect(
        commands.any(
          (args) => args.contains('tool/linux/Containerfile.fedora'),
        ),
        isTrue,
      );
      expect(
        rpmBundle,
        matches(r'/linux-fedora-[^/]+/work/build/linux/x64/release/bundle$'),
      );
    },
  );

  test('the Fedora container mounts no input inside the work tree: inputs '
      'go under /fedora-input, the SDK and pub cache mount points are '
      'created by the build user', () async {
    List<String>? fedoraRun;
    final missingMountPoints = <String>[];
    final rootPath = root.path;
    final sdk = '$rootPath/sdk';
    final pubCache = '$rootPath/pub-cache';
    await _release(
      root,
      observe: (command, _) {
        if (command.first != 'bash' || !command.contains('--cgroups=split')) {
          return;
        }
        fedoraRun = command;
        // Check while the container would start: the retry clears `work`.
        final work = _mounts(command).firstWhere((m) => m.target == rootPath);
        for (final target in [sdk, pubCache]) {
          final point = '${work.host}${target.substring(rootPath.length)}';
          if (!Directory(point).existsSync()) missingMountPoints.add(point);
        }
      },
    );

    final argv = fedoraRun!;
    final mounts = _mounts(argv);
    final work = mounts.singleWhere((m) => m.target == rootPath);
    expect(work.host, matches(r'/build/linux-fedora-[^/]+/work$'));
    final fedora = Directory(work.host).parent.path;
    expect(
      mounts.where((m) => m.target.startsWith('/fedora-input/')).toList(),
      [
        isA<_Mount>()
            .having(
              (m) => m.host,
              'host',
              matches(r'/build/linux-browser-\d+$'),
            )
            .having((m) => m.target, 'target', '/fedora-input/browser')
            .having((m) => m.options, 'options', 'ro'),
        isA<_Mount>()
            .having((m) => m.host, 'host', '$fedora/source.tar')
            .having((m) => m.target, 'target', '/fedora-input/source.tar')
            .having((m) => m.options, 'options', 'ro'),
      ],
    );
    // Only the SDK and pub cache keep their host paths (package_config.json
    // names them), and their mount points already exist in the work tree.
    expect(
      mounts
          .where((m) => m.target.startsWith('$rootPath/'))
          .map((m) => m.target),
      unorderedEquals([sdk, '$sdk/.git/config', pubCache]),
    );
    expect(missingMountPoints, isEmpty);
    expect(argv, contains('UNBOUND_BROWSER_BUNDLE=/fedora-input/browser'));
    final script = argv.indexWhere((arg) => arg.contains('tar -xf'));
    expect(argv[script], contains('tar -xf "\$output/source.tar"'));
    expect(argv[script + 2], '/fedora-input');
  });
}

final class _Mount {
  _Mount(String spec) : parts = spec.split(':');
  final List<String> parts;
  String get host => parts[0];
  String get target => parts[1];
  String? get options => parts.length > 2 ? parts[2] : null;
}

List<_Mount> _mounts(List<String> argv) => [
  for (var i = 0; i < argv.length - 1; i++)
    if (argv[i] == '-v') _Mount(argv[i + 1]),
];
