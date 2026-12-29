// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/run_android_diagnostics.dart';

const _target = 'integration_test/research_native_diagnostic_test.dart';
const _owner = 'com.marko.unboundchat';
const _diagnostic = '$_owner.researchdiagnostic';

class _Host {
  final commands = <List<String>>[];
  final output = <String>[];
  String package = _diagnostic;
  String before =
      'versionCode=600 minSdk=23\nfirstInstallTime=2026-10-01 12:00:00';
  String after =
      'versionCode=600 minSdk=23\nfirstInstallTime=2026-10-01 12:00:00';
  bool installedBefore = true;
  bool installedAfter = true;
  bool hasAapt = true;
  bool hasAnalyzer = true;
  bool ranTest = false;
  int testExit = 0;
  int buildExit = 0;
  bool throwOnTest = false;
  String serial = 'FAKE_SERIAL';

  String? find(String name) {
    if (name == 'aapt' && !hasAapt) return null;
    if (name == 'apkanalyzer' && !hasAnalyzer) return null;
    return name;
  }

  Future<ProcessResult> run(String executable, List<String> arguments) async {
    commands.add([executable, ...arguments]);
    String out = '';
    int code = 0;
    if (executable == 'adb') {
      if (arguments.contains('get-serialno')) {
        out = serial;
      } else if (arguments.contains('dumpsys')) {
        out = ranTest ? after : before;
      } else {
        final installed = ranTest ? installedAfter : installedBefore;
        // A matching diagnostic package is not evidence the owner is installed.
        out = 'package:$_diagnostic\n${installed ? 'package:$_owner\n' : ''}';
      }
    } else if (executable == 'aapt') {
      out = "package: name='$package' versionCode='1'";
    } else if (executable == 'apkanalyzer') {
      out = package;
    } else if (arguments.first == 'build') {
      code = buildExit;
    } else if (arguments.first == 'test') {
      ranTest = true;
      if (throwOnTest) {
        throw const ProcessException('flutter', [], 'fake launch failure');
      }
      code = testExit;
    }
    return ProcessResult(0, code, out, '');
  }

  Future<int> launch([List<String>? arguments]) => runAndroidDiagnostics(
    arguments ?? ['--device', 'FAKE_SERIAL', _target],
    runner: run,
    findTool: find,
    write: output.add,
  );
}

void main() {
  for (final package in [_owner, '$_diagnostic.extra', '', 'other.app']) {
    test('refuses wrong APK id: $package', () async {
      final host = _Host()..package = package;
      expect(await host.launch(), isNonZero);
      expect(host.ranTest, isFalse);
      expect(host.output.join('\n'), contains('REFUSING APK'));
      expect(host.commands.where((c) => c.contains('dumpsys')), hasLength(2));
    });
  }

  test('requires an explicit device before any process starts', () async {
    final host = _Host();
    expect(await host.launch([_target]), isNonZero);
    expect(host.output.join('\n'), contains('--device <serial> is required'));
    expect(host.commands, isEmpty);
  });

  test('refuses a device prefix that is not the exact serial', () async {
    final host = _Host()..serial = 'FAKE_SERIAL_suffix';
    expect(await host.launch(), isNonZero);
    expect(host.ranTest, isFalse);
  });

  for (final change in ['missing', 'version', 'install time', 'appeared']) {
    test('alarms when owner app changed: $change', () async {
      final host = _Host();
      switch (change) {
        case 'missing':
          host.installedAfter = false;
        case 'version':
          host.after = host.before.replaceFirst('600', '601');
        case 'install time':
          host.after = host.before.replaceFirst('10-01', '10-02');
        case 'appeared':
          host.installedBefore = false;
      }
      expect(await host.launch(), isNonZero);
      expect(host.ranTest, isTrue);
      expect(host.output.join('\n'), contains('ALARM: OWNER APP CHANGED!'));
    });
  }

  test('allows an owner app that stays absent', () async {
    final host = _Host()
      ..installedBefore = false
      ..installedAfter = false;
    expect(await host.launch(), 0);
    expect(host.commands.where((c) => c.contains('dumpsys')), isEmpty);
  });

  test('stops before the next target if the owner app changes', () async {
    final host = _Host()..installedAfter = false;
    expect(
      await host.launch(['--device', 'FAKE_SERIAL', _target, _target]),
      isNonZero,
    );
    expect(host.commands.where((c) => c.contains('test')), hasLength(1));
  });

  test('prebuilds each target and pins device and no-uninstall', () async {
    final host = _Host();
    expect(
      await host.launch([
        '--device',
        'FAKE_SERIAL',
        '--dart-define',
        'UNBOUND_RESEARCH_DIAGNOSTIC=true',
        '--dart-define=OTHER=value with spaces',
        _target,
        _target,
      ]),
      0,
    );
    final builds = host.commands.where((c) => c.contains('build')).toList();
    final tests = host.commands.where((c) => c.contains('test')).toList();
    expect(builds, hasLength(2));
    expect(tests, hasLength(2));
    for (final command in [...builds, ...tests]) {
      expect(command, contains('--no-pub'));
      expect(command, containsAllInOrder(['--flavor', 'playPublic']));
      expect(
        command,
        contains('--dart-define=UNBOUND_ANDROID_DIAGNOSTICS=true'),
      );
      expect(
        command,
        contains('--dart-define=UNBOUND_RESEARCH_DIAGNOSTIC=true'),
      );
      expect(command, contains('--dart-define=OTHER=value with spaces'));
    }
    for (final command in builds) {
      expect(command, containsAllInOrder(['--target', _target]));
    }
    for (final command in tests) {
      expect(command, contains('--no-uninstall'));
      expect(command, containsAllInOrder(['--device-id', 'FAKE_SERIAL']));
    }
    for (final command in host.commands.where((c) => c.first == 'adb')) {
      expect(command.take(3), ['adb', '-s', 'FAKE_SERIAL']);
      expect(command, isNot(contains('uninstall')));
    }
    final kinds = host.commands
        .map((c) => c.first == 'flutter' ? c[1] : c.first)
        .toList();
    expect(
      kinds,
      containsAllInOrder(['build', 'aapt', 'test', 'build', 'aapt', 'test']),
    );
  });

  test('uses apkanalyzer when aapt is missing', () async {
    final host = _Host()..hasAapt = false;
    expect(await host.launch(), 0);
    expect(
      host.commands.where((command) => command.first == 'apkanalyzer').single,
      [
        'apkanalyzer',
        'manifest',
        'application-id',
        'build/app/outputs/flutter-apk/app-playpublic-debug.apk',
      ],
    );
  });

  test('fails closed without an APK inspector', () async {
    final host = _Host()
      ..hasAapt = false
      ..hasAnalyzer = false;
    expect(await host.launch(), isNonZero);
    expect(host.commands, isEmpty);
  });

  test('fails closed without owner installation metadata', () async {
    final host = _Host()..before = 'unreadable';
    expect(await host.launch(), isNonZero);
    expect(host.ranTest, isFalse);
  });

  test('stops on test failure and still checks the owner', () async {
    final host = _Host()..testExit = 7;
    expect(
      await host.launch(['--device', 'FAKE_SERIAL', _target, _target]),
      isNonZero,
    );
    expect(host.commands.where((c) => c.contains('test')), hasLength(1));
    expect(host.commands.where((c) => c.contains('dumpsys')), hasLength(2));
    expect(host.output.join('\n'), contains('flutter exited 7'));
  });

  test('checks the owner even when launching Flutter throws', () async {
    final host = _Host()
      ..throwOnTest = true
      ..installedAfter = false;
    expect(await host.launch(), isNonZero);
    expect(host.output.join('\n'), contains('ALARM: OWNER APP CHANGED!'));
  });

  test('build failure refuses tests and still checks the owner', () async {
    final host = _Host()..buildExit = 8;
    expect(await host.launch(), isNonZero);
    expect(host.ranTest, isFalse);
    expect(host.commands.where((c) => c.contains('dumpsys')), hasLength(2));
  });

  test('dry run prints exact quoted commands and never runs them', () async {
    final host = _Host();
    expect(
      await host.launch([
        '--device',
        'FAKE_SERIAL',
        '--dry-run',
        '--dart-define=EXAMPLE=two words',
        _target,
      ]),
      0,
    );
    expect(host.commands, isEmpty);
    final output = host.output.join('\n');
    expect(
      output,
      contains('adb -s FAKE_SERIAL shell pm list packages $_owner'),
    );
    expect(
      output,
      contains(
        'aapt dump badging build/app/outputs/flutter-apk/app-playpublic-debug.apk',
      ),
    );
    expect(
      output,
      contains('flutter test --no-pub --no-uninstall --device-id FAKE_SERIAL'),
    );
    expect(output, contains("'--dart-define=EXAMPLE=two words'"));
    expect(output, contains('CHECK: APK package must equal $_diagnostic.'));
    expect(host.output.last, 'DRY RUN: no commands executed.');
  });

  for (final flag in [
    '--uninstall',
    '--use-application-binary=owner.apk',
    '--dart-define=UNBOUND_ANDROID_DIAGNOSTICS=false',
  ]) {
    test('rejects unsafe caller override: $flag', () async {
      final host = _Host();
      expect(
        await host.launch(['--device', 'FAKE_SERIAL', _target, flag]),
        isNonZero,
      );
      expect(host.commands, isEmpty);
    });
  }
}
