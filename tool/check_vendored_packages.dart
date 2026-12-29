// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:path/path.dart' as p;

const vendoredPackages = <VendoredPackage>[
  VendoredPackage(
    'shared_preferences_foundation',
    'third_party/shared_preferences_foundation',
  ),
  VendoredPackage('lucide_icons', 'third_party/lucide_icons'),
  VendoredPackage('phosphor_flutter', 'third_party/phosphor_flutter'),
  VendoredPackage(
    'scrollable_positioned_list',
    'third_party/scrollable_positioned_list',
  ),
  VendoredPackage(
    'flutter_inappwebview_android',
    'third_party/flutter_inappwebview_android',
  ),
  VendoredPackage(
    'flutter_local_notifications_linux',
    'third_party/flutter_local_notifications_linux',
  ),
  VendoredPackage('pdfium_dart', 'third_party/pdfium_dart'),
  VendoredPackage('pdfrx_engine', 'third_party/pdfrx_engine'),
];

final class VendoredPackage {
  const VendoredPackage(this.name, this.relativePath);

  final String name;
  final String relativePath;
}

final class VendoredCommand {
  const VendoredCommand({
    required this.label,
    required this.executable,
    required this.arguments,
    required this.workingDirectory,
  });

  final String label;
  final String executable;
  final List<String> arguments;
  final String workingDirectory;

  String get display =>
      <String>[executable, ...arguments].map(_quote).join(' ');
}

final class VendoredProcessResult {
  const VendoredProcessResult({
    required this.exitCode,
    this.stdout = '',
    this.stderr = '',
  });

  final int exitCode;
  final String stdout;
  final String stderr;
}

abstract interface class VendoredProcessRunner {
  Future<VendoredProcessResult> run(VendoredCommand command);
}

final class IoVendoredProcessRunner implements VendoredProcessRunner {
  const IoVendoredProcessRunner();

  @override
  Future<VendoredProcessResult> run(VendoredCommand command) async {
    try {
      // Windows resolves flutter.bat through cmd.exe. Unix launches binaries
      // directly so argument boundaries never depend on shell parsing.
      final result = await Process.run(
        command.executable,
        command.arguments,
        workingDirectory: command.workingDirectory,
        runInShell: Platform.isWindows,
      );
      return VendoredProcessResult(
        exitCode: result.exitCode,
        stdout: result.stdout.toString(),
        stderr: result.stderr.toString(),
      );
    } on ProcessException catch (error) {
      return VendoredProcessResult(exitCode: 127, stderr: error.toString());
    }
  }
}

List<VendoredCommand> vendoredCommands(Directory root) {
  final packageConfig = p.join(root.path, '.dart_tool', 'package_config.json');
  return [
    for (final package in vendoredPackages) ...[
      VendoredCommand(
        label: 'Analyze ${package.name}',
        executable: 'dart',
        arguments: [
          '--packages=$packageConfig',
          'analyze',
          '--fatal-infos',
          p.join(package.relativePath, 'lib'),
          p.join(package.relativePath, 'test'),
        ],
        workingDirectory: root.path,
      ),
      VendoredCommand(
        label: 'Resolve ${package.name}',
        executable: 'flutter',
        arguments: const ['pub', 'get', '--no-example'],
        workingDirectory: p.join(root.path, package.relativePath),
      ),
      VendoredCommand(
        label: 'Test ${package.name}',
        executable: 'flutter',
        arguments: const ['test', '--no-pub', '--reporter', 'compact', 'test'],
        workingDirectory: p.join(root.path, package.relativePath),
      ),
    ],
  ];
}

Future<int> runVendoredPackageCheck(
  List<String> arguments, {
  Directory? root,
  VendoredProcessRunner processRunner = const IoVendoredProcessRunner(),
  StringSink? output,
}) async {
  final sink = output ?? stdout;
  if (arguments.isNotEmpty) {
    sink.writeln('Usage: dart run tool/check_vendored_packages.dart');
    return 64;
  }

  final projectRoot = root ?? Directory.current;
  for (final command in vendoredCommands(projectRoot)) {
    sink.writeln('  ${command.label}...');
    final result = await processRunner.run(command);
    if (result.exitCode != 0) {
      sink.writeln('  FAIL: ${command.label} exited ${result.exitCode}.');
      sink.writeln('  Command: ${command.display}');
      final tail = _tail('${result.stdout}${result.stderr}').trim();
      if (tail.isNotEmpty) {
        sink
          ..writeln('  Captured output tail:')
          ..writeln(tail.split('\n').map((line) => '    $line').join('\n'));
      }
      return result.exitCode;
    }
    if (result.stdout.isNotEmpty) sink.write(result.stdout);
    if (result.stderr.isNotEmpty) sink.write(result.stderr);
  }

  sink.writeln('  Vendored package checks passed.');
  return 0;
}

Future<void> main(List<String> arguments) async {
  exitCode = await runVendoredPackageCheck(arguments);
}

String _quote(String argument) {
  if (argument.isEmpty) return "''";
  if (!RegExp(r'''[\s"']''').hasMatch(argument)) return argument;
  return '"${argument.replaceAll('"', '\\"')}"';
}

String _tail(String output) {
  const limit = 12000;
  if (output.length <= limit) return output;
  return output.substring(output.length - limit);
}
