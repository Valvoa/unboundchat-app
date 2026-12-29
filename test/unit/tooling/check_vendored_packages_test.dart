// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../tool/check_vendored_packages.dart';

void main() {
  late Directory fixtureRoot;

  setUp(() {
    fixtureRoot = Directory.systemTemp.createTempSync(
      'check_vendored_packages_test.',
    );
    for (final package in vendoredPackages) {
      Directory(
        p.join(fixtureRoot.path, package.relativePath, 'lib'),
      ).createSync(recursive: true);
      Directory(
        p.join(fixtureRoot.path, package.relativePath, 'test'),
      ).createSync(recursive: true);
    }
  });

  tearDown(() {
    fixtureRoot.deleteSync(recursive: true);
  });

  test('command plan preserves the PowerShell package order and flags', () {
    final commands = vendoredCommands(fixtureRoot);

    expect(commands, hasLength(24));
    expect(commands.map((command) => command.label), [
      for (final package in vendoredPackages) ...[
        'Analyze ${package.name}',
        'Resolve ${package.name}',
        'Test ${package.name}',
      ],
    ]);
    for (var index = 0; index < vendoredPackages.length; index++) {
      final package = vendoredPackages[index];
      final analyze = commands[index * 3];
      final resolve = commands[index * 3 + 1];
      final test = commands[index * 3 + 2];
      expect(analyze.executable, 'dart');
      expect(analyze.arguments, [
        '--packages=${p.join(fixtureRoot.path, '.dart_tool', 'package_config.json')}',
        'analyze',
        '--fatal-infos',
        p.join(package.relativePath, 'lib'),
        p.join(package.relativePath, 'test'),
      ]);
      expect(resolve.arguments, ['pub', 'get', '--no-example']);
      expect(
        resolve.workingDirectory,
        p.join(fixtureRoot.path, package.relativePath),
      );
      expect(test.arguments, [
        'test',
        '--no-pub',
        '--reporter',
        'compact',
        'test',
      ]);
      expect(test.workingDirectory, resolve.workingDirectory);
    }
  });

  test(
    'nonzero package command is propagated and remaining work stops',
    () async {
      final runner = FakeVendoredProcessRunner((command) {
        if (command.label == 'Resolve phosphor_flutter') {
          return const VendoredProcessResult(
            exitCode: 4,
            stdout: 'Package resolution succeeded',
          );
        }
        return const VendoredProcessResult(exitCode: 0);
      });
      final output = StringBuffer();

      final result = await runVendoredPackageCheck(
        const [],
        root: fixtureRoot,
        processRunner: runner,
        output: output,
      );

      expect(result, 4);
      expect(runner.commands.last.label, 'Resolve phosphor_flutter');
      expect(
        runner.commands.map((command) => command.label),
        isNot(contains('Test phosphor_flutter')),
      );
      expect(
        output.toString(),
        contains('Command: flutter pub get --no-example'),
      );
    },
  );
}

final class FakeVendoredProcessRunner implements VendoredProcessRunner {
  FakeVendoredProcessRunner(this._resultFor);

  final VendoredProcessResult Function(VendoredCommand command) _resultFor;
  final commands = <VendoredCommand>[];

  @override
  Future<VendoredProcessResult> run(VendoredCommand command) async {
    commands.add(command);
    return _resultFor(command);
  }
}
