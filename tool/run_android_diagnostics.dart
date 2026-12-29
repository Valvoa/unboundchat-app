// SPDX-License-Identifier: MIT
/// Android integration tests with host-side protection for the owner's app.
///
/// Flutter test currently cannot consume --use-application-binary. Prebuilding
/// makes its package resolver read the APK instead of the production namespace;
/// --no-uninstall independently disables its destructive teardown.
library;

import 'dart:io';

const _ownerPackage = 'com.marko.unboundchat';
const _diagnosticPackage = '$_ownerPackage.researchdiagnostic';
const _diagnosticDefine = 'UNBOUND_ANDROID_DIAGNOSTICS=true';
const _apk = 'build/app/outputs/flutter-apk/app-playpublic-debug.apk';
const _usage = '''Usage: dart run tool/run_android_diagnostics.dart
  --device <serial> [--dry-run] [--dart-define NAME=VALUE] <test.dart> ...

Requires explicit integration_test/*.dart targets and an exact Android serial.
Builds playPublic/debug with --dart-define=UNBOUND_ANDROID_DIAGNOSTICS=true.
Gradle must opt this define into .researchdiagnostic; any other APK is refused.
Checks the APK id with aapt/apkanalyzer before each test. Uses --no-uninstall.
Flutter test has no --use-application-binary option in this Flutter version.
The owner app's presence, versionCode and firstInstallTime must stay unchanged.
--dry-run prints commands and checks, without starting any process.
''';

/// Injection seam: tests never start Flutter, adb, or Android SDK processes.
typedef DiagnosticProcessRunner =
    Future<ProcessResult> Function(String executable, List<String> arguments);

/// Locates tools without executing them, including during a dry run.
typedef DiagnosticToolFinder = String? Function(String name);

Future<void> main(List<String> arguments) async {
  exitCode = await runAndroidDiagnostics(arguments);
}

/// Returns nonzero on an unsafe APK, failed command, or changed owner app.
Future<int> runAndroidDiagnostics(
  List<String> arguments, {
  DiagnosticProcessRunner? runner,
  DiagnosticToolFinder? findTool,
  void Function(String)? write,
}) async {
  final void Function(String) output =
      write ?? (message) => stdout.writeln(message);
  if (arguments.length == 1 &&
      (arguments.single == '--help' || arguments.single == '-h')) {
    output(_usage);
    return 0;
  }
  try {
    final options = _Options.parse(arguments);
    final find = findTool ?? _findTool;
    final adb = find('adb');
    final flutter = find('flutter');
    final aapt = find('aapt');
    final analyzer = aapt == null ? find('apkanalyzer') : null;
    if (adb == null || flutter == null || (aapt == null && analyzer == null)) {
      throw StateError('Requires flutter, adb and aapt or apkanalyzer.');
    }
    final session = _Session(
      options,
      runner ?? _runProcess,
      output,
      adb,
      flutter,
      aapt ?? analyzer!,
      aapt != null,
    );
    await session.run();
    output(
      options.dryRun
          ? 'DRY RUN: no commands executed.'
          : 'PASS: owner app unchanged; diagnostics passed.',
    );
    return 0;
  } catch (error) {
    output('FAIL: $error');
    return 1;
  }
}

class _Options {
  _Options(this.device, this.tests, this.defines, this.dryRun);

  final String device;
  final List<String> tests;
  final List<String> defines;
  final bool dryRun;

  static _Options parse(List<String> arguments) {
    String? device;
    var dryRun = false;
    final tests = <String>[];
    final defines = <String>[];
    for (var i = 0; i < arguments.length; i++) {
      final argument = arguments[i];
      String value() {
        if (++i >= arguments.length || arguments[i].startsWith('--')) {
          throw FormatException('Missing value for $argument');
        }
        return arguments[i];
      }

      if (argument == '--device') {
        if (device != null) throw const FormatException('Duplicate --device');
        device = value();
      } else if (argument == '--dry-run') {
        dryRun = true;
      } else if (argument == '--dart-define' ||
          argument.startsWith('--dart-define=')) {
        final define = argument == '--dart-define'
            ? value()
            : argument.substring('--dart-define='.length);
        if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*=').hasMatch(define) ||
            define.startsWith('UNBOUND_ANDROID_DIAGNOSTICS=')) {
          throw const FormatException('Invalid or reserved dart define');
        }
        defines.add('--dart-define=$define');
      } else if (RegExp(
        r'^integration_test/[a-zA-Z0-9_/-]+\.dart$',
      ).hasMatch(argument)) {
        tests.add(argument);
      } else {
        throw FormatException('Unsupported argument: $argument');
      }
    }
    if (device == null ||
        device.isEmpty ||
        device.startsWith('-') ||
        device.contains(RegExp(r'\s'))) {
      throw const FormatException('An explicit --device <serial> is required');
    }
    if (tests.isEmpty) {
      throw const FormatException('At least one test is required');
    }
    return _Options(device, tests, [
      ...defines,
      '--dart-define=$_diagnosticDefine',
    ], dryRun);
  }
}

class _Session {
  _Session(
    this.options,
    this.runner,
    this.write,
    this.adb,
    this.flutter,
    this.inspector,
    this.useAapt,
  );

  final _Options options;
  final DiagnosticProcessRunner runner;
  final void Function(String) write;
  final String adb;
  final String flutter;
  final String inspector;
  final bool useAapt;

  Future<ProcessResult> command(
    String executable,
    List<String> arguments, {
    bool echo = false,
  }) async {
    write(([executable, ...arguments].map(_quote)).join(' '));
    if (options.dryRun) return ProcessResult(0, 0, '', '');
    final result = await runner(executable, arguments);
    if (echo) {
      if (result.stdout.toString().isNotEmpty) write(result.stdout.toString());
      if (result.stderr.toString().isNotEmpty) write(result.stderr.toString());
    }
    if (result.exitCode != 0) {
      throw StateError('$executable exited ${result.exitCode}');
    }
    return result;
  }

  Future<ProcessResult> deviceCommand(List<String> arguments) =>
      command(adb, ['-s', options.device, ...arguments]);

  Future<void> run() async {
    final serial = await deviceCommand(['get-serialno']);
    if (!options.dryRun && serial.stdout.toString().trim() != options.device) {
      throw StateError('Device serial did not match --device exactly');
    }
    final before = await ownerState();
    for (final test in options.tests) {
      try {
        await command(flutter, [
          'build',
          'apk',
          '--no-pub',
          '--debug',
          '--flavor',
          'playPublic',
          '--target',
          test,
          ...options.defines,
        ], echo: true);
        final package = await command(
          inspector,
          useAapt
              ? ['dump', 'badging', _apk]
              : ['manifest', 'application-id', _apk],
        );
        final id = useAapt
            ? RegExp(
                r"^package: name='([^']+)'",
                multiLine: true,
              ).firstMatch(package.stdout.toString())?.group(1)
            : package.stdout.toString().trim();
        if (!options.dryRun && id != _diagnosticPackage) {
          throw StateError(
            'REFUSING APK package $id; expected $_diagnosticPackage. Owner package $_ownerPackage is forbidden.',
          );
        }
        write('CHECK: APK package must equal $_diagnosticPackage.');
        // No arbitrary Flutter flags are forwarded: callers cannot undo this.
        await command(flutter, [
          'test',
          '--no-pub',
          '--no-uninstall',
          '--device-id',
          options.device,
          '--flavor',
          'playPublic',
          ...options.defines,
          test,
        ], echo: true);
      } finally {
        // Check even on failure, before another target can start.
        final after = await ownerState();
        if (!options.dryRun && before != after) {
          throw StateError(
            'ALARM: OWNER APP CHANGED! $_ownerPackage presence, versionCode or firstInstallTime changed. Stop all device tests.',
          );
        }
        write(
          'CHECK: owner app presence, versionCode and firstInstallTime unchanged.',
        );
      }
    }
  }

  Future<String> ownerState() async {
    final installed = await deviceCommand([
      'shell',
      'pm',
      'list',
      'packages',
      _ownerPackage,
    ]);
    final lines = installed.stdout
        .toString()
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.any(
      (line) => !RegExp(r'^package:[a-zA-Z0-9_.]+$').hasMatch(line),
    )) {
      throw StateError('Cannot read owner app installation state');
    }
    final present = lines.contains('package:$_ownerPackage');
    write(
      'Owner app installed: ${options.dryRun ? '(checked at run time)' : present}',
    );
    if (!present && !options.dryRun) return 'absent';
    final dump = await deviceCommand([
      'shell',
      'dumpsys',
      'package',
      _ownerPackage,
    ]);
    final text = dump.stdout.toString();
    final version = RegExp(
      r'^\s*versionCode=(\d+)\b',
      multiLine: true,
    ).firstMatch(text)?.group(1);
    final times = RegExp(
      r'^\s*firstInstallTime=(.+)$',
      multiLine: true,
    ).allMatches(text).map((match) => match.group(1)!.trim()).toList()..sort();
    if (!options.dryRun &&
        (version == null ||
            times.isEmpty ||
            times.any((time) => time.isEmpty))) {
      throw StateError('Cannot read owner versionCode/firstInstallTime');
    }
    final state = 'versionCode=$version; firstInstallTime=${times.join('|')}';
    if (!options.dryRun) write('Owner app: $state');
    return state;
  }
}

String _quote(String value) => RegExp(r'^[a-zA-Z0-9_./:=+-]+$').hasMatch(value)
    ? value
    : "'${value.replaceAll("'", "'\\''")}'";

Future<ProcessResult> _runProcess(String executable, List<String> arguments) =>
    Process.run(executable, arguments, runInShell: Platform.isWindows);

String? _findTool(String name) {
  final suffix = Platform.isWindows
      ? (name == 'flutter' || name == 'apkanalyzer' ? '.bat' : '.exe')
      : '';
  final separator = Platform.isWindows ? ';' : ':';
  final candidates = <String>[
    for (final path in (Platform.environment['PATH'] ?? '').split(separator))
      '$path/$name$suffix',
  ];
  final sdkRoots = <String>{
    if (Platform.environment['ANDROID_HOME'] case final String root) root,
    if (Platform.environment['ANDROID_SDK_ROOT'] case final String root) root,
  };
  final properties = File('android/local.properties');
  if (properties.existsSync()) {
    for (final line in properties.readAsLinesSync()) {
      if (line.startsWith('sdk.dir=')) {
        sdkRoots.add(
          line
              .substring('sdk.dir='.length)
              .replaceAll(r'\\', r'\')
              .replaceAll(r'\:', ':'),
        );
      }
    }
  }
  for (final root in sdkRoots) {
    candidates.add('$root/platform-tools/$name$suffix');
    for (final directory in ['build-tools', 'cmdline-tools']) {
      final parent = Directory('$root/$directory');
      if (!parent.existsSync()) continue;
      final children = parent.listSync().whereType<Directory>().toList()
        ..sort((left, right) => right.path.compareTo(left.path));
      for (final child in children) {
        candidates.add(
          '${child.path}/${directory == 'cmdline-tools' ? 'bin/' : ''}$name$suffix',
        );
      }
    }
  }
  for (final candidate in candidates) {
    if (File(candidate).existsSync()) return candidate;
  }
  return null;
}
