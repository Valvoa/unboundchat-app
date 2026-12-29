// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

const _recorderIdentity = 'unboundchat-android-wrapper-recorder-v1';
const _callerRecorderIdentity = 'unboundchat-build-all-caller-recorder-v1';
const _nativePreferenceVariable = 'PSNativeCommandUseErrorActionPreference';

const _invokeWrapperCommand = r'''
$ErrorActionPreference = "Stop"
$requestedPreference =
    $env:UNBOUND_QUALIFICATION_NATIVE_PREFERENCE -eq "true"
$PSNativeCommandUseErrorActionPreference = $requestedPreference
switch ($env:UNBOUND_QUALIFICATION_CASE) {
    "default" {
        & $env:UNBOUND_QUALIFICATION_WRAPPER
    }
    "debug-staging" {
        & $env:UNBOUND_QUALIFICATION_WRAPPER `
            -Debug -HermesEnvironment "staging"
    }
    "release-skip-production" {
        & $env:UNBOUND_QUALIFICATION_WRAPPER `
            -Release -SkipSentryUpload -HermesEnvironment "production"
    }
    "bundle" {
        & $env:UNBOUND_QUALIFICATION_WRAPPER -Bundle
    }
    "all-staging" {
        & $env:UNBOUND_QUALIFICATION_WRAPPER `
            -All -HermesEnvironment "staging"
    }
    "debug" {
        & $env:UNBOUND_QUALIFICATION_WRAPPER -Debug
    }
    default {
        exit 99
    }
}
$wrapperExitCode = $LASTEXITCODE
if ($PSNativeCommandUseErrorActionPreference -ne $requestedPreference) {
    exit 98
}
exit $wrapperExitCode
''';

const _recorderSource = r'''
import 'dart:convert';
import 'dart:io';

const identity = 'unboundchat-android-wrapper-recorder-v1';

void main(List<String> arguments) {
  final outputPath =
      Platform.environment['UNBOUND_QUALIFICATION_RECORDER_OUTPUT'];
  final requestedExit = int.tryParse(
    Platform.environment['UNBOUND_QUALIFICATION_RECORDER_EXIT'] ?? '',
  );
  if (outputPath == null || requestedExit == null) {
    stderr.writeln('Recorder setup is incomplete.');
    exitCode = 97;
    return;
  }

  File(outputPath).writeAsStringSync(
    '${jsonEncode({
      'identity': identity,
      'script': File.fromUri(Platform.script).absolute.path,
      'workingDirectory': Directory.current.absolute.path,
      'arguments': arguments,
    })}\n',
    mode: FileMode.append,
    flush: true,
  );
  exitCode = requestedExit;
}
''';

const _callerChildSource = r'''
$recordPath = $env:UNBOUND_QUALIFICATION_CALLER_OUTPUT
$scriptName = [System.IO.Path]::GetFileName($PSCommandPath)
$platform = switch ($scriptName) {
    "build_windows.ps1" { "WINDOWS" }
    "build_android.ps1" { "ANDROID" }
    default { exit 96 }
}
$behavior = [Environment]::GetEnvironmentVariable(
    "UNBOUND_QUALIFICATION_${platform}_BEHAVIOR"
)
$exitText = [Environment]::GetEnvironmentVariable(
    "UNBOUND_QUALIFICATION_${platform}_EXIT"
)
$requestedExit = 0
if ($null -eq $recordPath -or
    -not [int]::TryParse(
        $exitText,
        [ref]$requestedExit
    )) {
    exit 97
}

$record = [ordered]@{
    identity = "unboundchat-build-all-caller-recorder-v1"
    script = $PSCommandPath
    workingDirectory = (Get-Location).Path
    arguments = @($args | ForEach-Object { [string]$_ })
}
$line = $record | ConvertTo-Json -Compress
[System.IO.File]::AppendAllText($recordPath, "$line`n")
switch ($behavior) {
    "exit" { exit $requestedExit }
    "return" { return }
    "throw" { throw "Synthetic $platform child failure." }
    default { exit 95 }
}
''';

final class QualificationFailure implements Exception {
  const QualificationFailure(this.message);

  final String message;

  @override
  String toString() => message;
}

final class _RecordedInvocation {
  const _RecordedInvocation({
    required this.identity,
    required this.script,
    required this.workingDirectory,
    required this.arguments,
  });

  factory _RecordedInvocation.parse(String source) {
    final decoded = jsonDecode(source);
    if (decoded is! Map<String, dynamic>) {
      throw const QualificationFailure('Recorder output is not an object.');
    }
    final arguments = decoded['arguments'];
    if (arguments is! List || arguments.any((value) => value is! String)) {
      throw const QualificationFailure('Recorder arguments are malformed.');
    }
    return _RecordedInvocation(
      identity: decoded['identity'] as String? ?? '',
      script: decoded['script'] as String? ?? '',
      workingDirectory: decoded['workingDirectory'] as String? ?? '',
      arguments: arguments.cast<String>(),
    );
  }

  final String identity;
  final String script;
  final String workingDirectory;
  final List<String> arguments;
}

final class _WrapperCase {
  const _WrapperCase({
    required this.label,
    required this.caseName,
    required this.expectedToolArguments,
    required this.nativePreference,
    this.recorderExitCode = 0,
  });

  final String label;
  final String caseName;
  final List<String> expectedToolArguments;
  final bool nativePreference;
  final int recorderExitCode;
}

final class _WrapperResult {
  const _WrapperResult({required this.process, required this.recordFile});

  final ProcessResult process;
  final File recordFile;
}

final class _CallerResult {
  const _CallerResult({required this.process, required this.recordFile});

  final ProcessResult process;
  final File recordFile;
}

enum _CallerBehavior { exit, returnNormally, throwError }

final class _CallerChild {
  const _CallerChild({
    required this.platform,
    required this.script,
    required this.arguments,
    required this.behavior,
    required this.exitCode,
  });

  final String platform;
  final File script;
  final List<String> arguments;
  final _CallerBehavior behavior;
  final int exitCode;
}

final class _BuildAllCase {
  const _BuildAllCase({
    required this.label,
    required this.switches,
    required this.children,
    required this.expectedSuccess,
    required this.expectedFailure,
    required this.expectedExitCode,
  });

  final String label;
  final List<String> switches;
  final List<_CallerChild> children;
  final List<String> expectedSuccess;
  final List<String> expectedFailure;
  final int expectedExitCode;
}

Future<void> main(List<String> arguments) async {
  Directory? wrapperFixture;
  Directory? callerFixture;
  try {
    final powerShell = _parsePowerShell(arguments);
    await _validatePowerShell(powerShell);

    final fixtureParent = Directory(
      '${Directory.current.absolute.path}/build/test',
    )..createSync(recursive: true);
    wrapperFixture = await fixtureParent.createTemp(
      'android wrapper qualification with spaces ',
    );
    if (!wrapperFixture.path.contains(' ')) {
      throw const QualificationFailure('The scratch path must contain spaces.');
    }

    final productionWrapper = File('scripts/build_android.ps1').absolute;
    final wrapper = File('${wrapperFixture.path}/scripts/build_android.ps1');
    wrapper.parent.createSync(recursive: true);
    final wrapperBytes = productionWrapper.readAsBytesSync();
    wrapper.writeAsBytesSync(wrapperBytes, flush: true);

    _assertSafeWrapperScratch(wrapperFixture);
    final missingStub = await _runWrapper(
      powerShell: powerShell,
      fixture: wrapperFixture,
      wrapper: wrapper,
      caseName: 'default',
      nativePreference: false,
      recorderExitCode: 0,
      recordName: 'missing-stub.jsonl',
    );
    if (missingStub.process.exitCode == 0 ||
        missingStub.recordFile.existsSync()) {
      throw const QualificationFailure(
        'The missing-stub safety check did not fail safely.',
      );
    }
    stdout.writeln(
      'PASS safety negative: missing stub failed with exit '
      '${missingStub.process.exitCode}; no recorder ran.',
    );

    final recorder = File('${wrapperFixture.path}/tool/build_android.dart');
    recorder.parent.createSync(recursive: true);
    recorder.writeAsStringSync(_recorderSource, flush: true);

    final wrapperSource = utf8.decode(wrapperBytes);
    wrapper.writeAsStringSync(
      _removeNativePreferenceFix(wrapperSource),
      flush: true,
    );
    await _expectRedProof(
      label: 'native preference promotion',
      powerShell: powerShell,
      fixture: wrapperFixture,
      wrapper: wrapper,
      recorder: recorder,
      caseName: 'debug',
      nativePreference: true,
      expectedArguments: const ['--debug', '--hermes-environment=off'],
      recorderExitCode: 37,
      recordName: 'red-native-preference.jsonl',
    );

    const exactExit = r'exit $DartExitCode';
    if (_occurrences(wrapperSource, exactExit) != 1) {
      throw const QualificationFailure(
        'Could not make the swallowed-exit red-proof copy.',
      );
    }
    wrapper.writeAsStringSync(
      wrapperSource.replaceFirst(exactExit, 'exit 0'),
      flush: true,
    );
    await _expectRedProof(
      label: 'swallowed child exit',
      powerShell: powerShell,
      fixture: wrapperFixture,
      wrapper: wrapper,
      recorder: recorder,
      caseName: 'debug',
      nativePreference: false,
      expectedArguments: const ['--debug', '--hermes-environment=off'],
      recorderExitCode: 37,
      recordName: 'red-swallowed-exit.jsonl',
    );

    wrapper.writeAsBytesSync(wrapperBytes, flush: true);
    if (!_sameBytes(wrapper.readAsBytesSync(), wrapperBytes)) {
      throw const QualificationFailure(
        'The copied wrapper was not restored byte for byte.',
      );
    }

    final cases = <_WrapperCase>[
      const _WrapperCase(
        label: 'default',
        caseName: 'default',
        expectedToolArguments: ['--hermes-environment=off'],
        nativePreference: false,
      ),
      const _WrapperCase(
        label: 'Debug staging',
        caseName: 'debug-staging',
        expectedToolArguments: ['--debug', '--hermes-environment=staging'],
        nativePreference: true,
      ),
      const _WrapperCase(
        label: 'Release SkipSentryUpload production',
        caseName: 'release-skip-production',
        expectedToolArguments: [
          '--release',
          '--skip-sentry-upload',
          '--hermes-environment=production',
        ],
        nativePreference: false,
      ),
      const _WrapperCase(
        label: 'Bundle',
        caseName: 'bundle',
        expectedToolArguments: ['--bundle', '--hermes-environment=off'],
        nativePreference: true,
      ),
      const _WrapperCase(
        label: 'All staging',
        caseName: 'all-staging',
        expectedToolArguments: ['--all', '--hermes-environment=staging'],
        nativePreference: false,
      ),
      for (final nativePreference in [false, true])
        _WrapperCase(
          label: 'exact exit 37, native preference $nativePreference',
          caseName: 'debug',
          expectedToolArguments: const ['--debug', '--hermes-environment=off'],
          nativePreference: nativePreference,
          recorderExitCode: 37,
        ),
    ];

    for (var index = 0; index < cases.length; index++) {
      final testCase = cases[index];
      final result = await _runWrapper(
        powerShell: powerShell,
        fixture: wrapperFixture,
        wrapper: wrapper,
        caseName: testCase.caseName,
        nativePreference: testCase.nativePreference,
        recorderExitCode: testCase.recorderExitCode,
        recordName: 'actual-$index.jsonl',
      );
      _assertInvocation(
        result: result,
        fixture: wrapperFixture,
        recorder: recorder,
        expectedArguments: testCase.expectedToolArguments,
        expectedExitCode: testCase.recorderExitCode,
      );
      stdout.writeln(
        'PASS checked-in bytes ${testCase.label}: exact arguments; exit '
        '${result.process.exitCode}.',
      );
    }

    final crlfWrapperSource = wrapperSource.replaceAll(
      RegExp(r'\r?\n'),
      '\r\n',
    );
    wrapper.writeAsStringSync(
      _removeNativePreferenceFix(crlfWrapperSource),
      flush: true,
    );
    await _expectRedProof(
      label: 'CRLF native preference promotion',
      powerShell: powerShell,
      fixture: wrapperFixture,
      wrapper: wrapper,
      recorder: recorder,
      caseName: 'debug',
      nativePreference: true,
      expectedArguments: const ['--debug', '--hermes-environment=off'],
      recorderExitCode: 37,
      recordName: 'red-crlf-native-preference.jsonl',
    );

    wrapper.writeAsStringSync(crlfWrapperSource, flush: true);
    final correctedCrlf = await _runWrapper(
      powerShell: powerShell,
      fixture: wrapperFixture,
      wrapper: wrapper,
      caseName: 'debug',
      nativePreference: true,
      recorderExitCode: 37,
      recordName: 'actual-crlf-exit-37.jsonl',
    );
    _assertInvocation(
      result: correctedCrlf,
      fixture: wrapperFixture,
      recorder: recorder,
      expectedArguments: const ['--debug', '--hermes-environment=off'],
      expectedExitCode: 37,
    );
    stdout.writeln(
      'PASS CRLF copy corrected native preference: exact arguments; exit 37.',
    );

    wrapper.writeAsBytesSync(wrapperBytes, flush: true);
    if (!_sameBytes(wrapper.readAsBytesSync(), wrapperBytes) ||
        !_sameBytes(productionWrapper.readAsBytesSync(), wrapperBytes)) {
      throw const QualificationFailure(
        'The checked-in wrapper bytes were not preserved exactly.',
      );
    }

    stdout.writeln(
      'PASS Android wrapper qualification: ${cases.length} byte-exact '
      'checked-in-wrapper cases, 2 CRLF-copy cases, 3 red proofs, 1 safety '
      'negative.',
    );

    callerFixture = await fixtureParent.createTemp(
      'build all caller qualification with spaces ',
    );
    if (!callerFixture.path.contains(' ')) {
      throw const QualificationFailure(
        'The caller scratch path must contain spaces.',
      );
    }
    await _qualifyBuildAllCaller(
      powerShell: powerShell,
      fixture: callerFixture,
    );
  } on QualificationFailure catch (error) {
    stderr.writeln('ERROR: ${error.message}');
    exitCode = 1;
  } on FileSystemException catch (error) {
    stderr.writeln('ERROR: qualification fixture failed: ${error.message}');
    exitCode = 1;
  } on ProcessException catch (error) {
    stderr.writeln('ERROR: PowerShell could not run: ${error.message}');
    exitCode = 1;
  } on FormatException catch (error) {
    stderr.writeln('ERROR: ${error.message}');
    exitCode = 2;
  } finally {
    if (wrapperFixture != null && wrapperFixture.existsSync()) {
      wrapperFixture.deleteSync(recursive: true);
    }
    if (callerFixture != null && callerFixture.existsSync()) {
      callerFixture.deleteSync(recursive: true);
    }
  }
}

String _parsePowerShell(List<String> arguments) {
  if (arguments.length != 1 || !arguments.single.startsWith('--powershell=')) {
    throw const FormatException(
      'Use exactly --powershell=<absolute executable path>.',
    );
  }
  final path = arguments.single.substring('--powershell='.length);
  final absolute = Platform.isWindows
      ? RegExp(r'^(?:[A-Za-z]:[\\/]|\\\\)').hasMatch(path)
      : path.startsWith('/');
  if (path.isEmpty || !absolute) {
    throw const FormatException('The PowerShell path must be absolute.');
  }
  if (!File(path).existsSync()) {
    throw QualificationFailure('PowerShell does not exist at $path.');
  }
  return path;
}

Future<void> _validatePowerShell(String powerShell) async {
  final result = await Process.run(powerShell, const [
    '-NoLogo',
    '-NoProfile',
    '-NonInteractive',
    '-Command',
    r'if (-not (Test-Path Variable:PSNativeCommandUseErrorActionPreference)) '
        r'{ exit 93 }; $PSVersionTable.PSVersion.ToString()',
  ]);
  if (result.exitCode != 0 || (result.stdout as String).trim().isEmpty) {
    throw QualificationFailure(
      'PowerShell is unusable or does not support '
      '$_nativePreferenceVariable (exit ${result.exitCode}).',
    );
  }
  stdout.writeln(
    'PASS PowerShell runtime: ${(result.stdout as String).trim()}',
  );
}

void _assertSafeWrapperScratch(Directory fixture) {
  final forbidden = [
    'pubspec.yaml',
    'android',
    'assets',
    '.dart_tool',
    'scripts/.sentryconfig',
  ];
  for (final relative in forbidden) {
    final path = '${fixture.path}/$relative';
    if (File(path).existsSync() || Directory(path).existsSync()) {
      throw QualificationFailure('Unsafe scratch content found: $relative.');
    }
  }
}

Future<void> _qualifyBuildAllCaller({
  required String powerShell,
  required Directory fixture,
}) async {
  final productionCaller = File('scripts/build_all.ps1').absolute;
  final callerBytes = productionCaller.readAsBytesSync();
  final caller = File('${fixture.path}/scripts/build_all.ps1');
  caller.parent.createSync(recursive: true);
  caller.writeAsBytesSync(callerBytes, flush: true);
  if (!_sameBytes(caller.readAsBytesSync(), callerBytes)) {
    throw const QualificationFailure(
      'The build_all caller copy was not byte exact.',
    );
  }

  File('${fixture.path}/pubspec.yaml').writeAsStringSync(
    'name: harmless_build_all_fixture\nversion: 9.8.7+654\n',
    flush: true,
  );
  final windowsChild = File('${fixture.path}/scripts/build_windows.ps1');
  final androidChild = File('${fixture.path}/scripts/build_android.ps1');
  windowsChild.writeAsStringSync(_callerChildSource, flush: true);
  androidChild.writeAsStringSync(_callerChildSource, flush: true);
  _assertSafeCallerScratch(fixture);

  _CallerChild windows(_CallerBehavior behavior, int exitCode) => _CallerChild(
    platform: 'Windows',
    script: windowsChild,
    arguments: const [],
    behavior: behavior,
    exitCode: exitCode,
  );
  _CallerChild android(_CallerBehavior behavior, int exitCode) => _CallerChild(
    platform: 'Android',
    script: androidChild,
    arguments: const ['-All'],
    behavior: behavior,
    exitCode: exitCode,
  );

  final cases = <_BuildAllCase>[
    _BuildAllCase(
      label: 'Android only 0',
      switches: const ['-Android'],
      children: [android(_CallerBehavior.exit, 0)],
      expectedSuccess: const ['Android'],
      expectedFailure: const [],
      expectedExitCode: 0,
    ),
    _BuildAllCase(
      label: 'Android only 37',
      switches: const ['-Android'],
      children: [android(_CallerBehavior.exit, 37)],
      expectedSuccess: const [],
      expectedFailure: const ['Android'],
      expectedExitCode: 37,
    ),
    _BuildAllCase(
      label: 'Windows only 0',
      switches: const ['-Windows'],
      children: [windows(_CallerBehavior.exit, 0)],
      expectedSuccess: const ['Windows'],
      expectedFailure: const [],
      expectedExitCode: 0,
    ),
    _BuildAllCase(
      label: 'Windows only 37',
      switches: const ['-Windows'],
      children: [windows(_CallerBehavior.exit, 37)],
      expectedSuccess: const [],
      expectedFailure: const ['Windows'],
      expectedExitCode: 37,
    ),
    _BuildAllCase(
      label: 'Windows 37 then Android normal return',
      switches: const ['-Windows', '-Android'],
      children: [
        windows(_CallerBehavior.exit, 37),
        android(_CallerBehavior.returnNormally, 0),
      ],
      expectedSuccess: const ['Android'],
      expectedFailure: const ['Windows'],
      expectedExitCode: 37,
    ),
    _BuildAllCase(
      label: 'Windows 0 then Android 37',
      switches: const ['-Windows', '-Android'],
      children: [
        windows(_CallerBehavior.exit, 0),
        android(_CallerBehavior.exit, 37),
      ],
      expectedSuccess: const ['Windows'],
      expectedFailure: const ['Android'],
      expectedExitCode: 37,
    ),
    _BuildAllCase(
      label: 'Windows 37 then Android 41',
      switches: const ['-Windows', '-Android'],
      children: [
        windows(_CallerBehavior.exit, 37),
        android(_CallerBehavior.exit, 41),
      ],
      expectedSuccess: const [],
      expectedFailure: const ['Windows', 'Android'],
      expectedExitCode: 37,
    ),
    _BuildAllCase(
      label: 'Windows throws then Android 0',
      switches: const ['-Windows', '-Android'],
      children: [
        windows(_CallerBehavior.throwError, 0),
        android(_CallerBehavior.exit, 0),
      ],
      expectedSuccess: const ['Android'],
      expectedFailure: const ['Windows'],
      expectedExitCode: 1,
    ),
  ];

  for (var index = 0; index < cases.length; index++) {
    final testCase = cases[index];
    final result = await _runBuildAllCaller(
      powerShell: powerShell,
      fixture: fixture,
      caller: caller,
      testCase: testCase,
      recordName: 'caller-case-$index.jsonl',
    );
    _assertBuildAllCase(result: result, fixture: fixture, testCase: testCase);
    stdout.writeln(
      'PASS build_all ${testCase.label}: exact calls and summary; caller '
      'exit ${testCase.expectedExitCode}.',
    );
  }

  final callerSource = utf8.decode(callerBytes);
  caller.writeAsStringSync(
    _removeBuildAllWindowsExitCheck(callerSource),
    flush: true,
  );
  final windowsRedCase = _BuildAllCase(
    label: 'Windows red mutation',
    switches: const ['-Windows'],
    children: [windows(_CallerBehavior.exit, 37)],
    expectedSuccess: const [],
    expectedFailure: const ['Windows'],
    expectedExitCode: 37,
  );
  final windowsRed = await _runBuildAllCaller(
    powerShell: powerShell,
    fixture: fixture,
    caller: caller,
    testCase: windowsRedCase,
    recordName: 'caller-red-windows-37.jsonl',
  );
  _assertRecordedCallerChildren(
    result: windowsRed,
    fixture: fixture,
    expectedChildren: windowsRedCase.children,
  );
  QualificationFailure? windowsDetected;
  try {
    _assertBuildAllCase(
      result: windowsRed,
      fixture: fixture,
      testCase: windowsRedCase,
    );
  } on QualificationFailure catch (error) {
    windowsDetected = error;
  }
  final windowsRedOutput = windowsRed.process.stdout as String;
  if (windowsDetected == null ||
      windowsRed.process.exitCode != 0 ||
      !windowsRedOutput.contains('Succeeded: Windows')) {
    throw const QualificationFailure(
      'The Windows red mutation did not reproduce false success and exit 0.',
    );
  }
  stdout.writeln(
    'PASS red proof build_all Windows exit check: false Windows success and '
    'caller exit 0 were detected.',
  );

  caller.writeAsBytesSync(callerBytes, flush: true);
  if (!_sameBytes(caller.readAsBytesSync(), callerBytes)) {
    throw const QualificationFailure(
      'The build_all caller copy was not restored byte for byte.',
    );
  }
  final windowsRestored = await _runBuildAllCaller(
    powerShell: powerShell,
    fixture: fixture,
    caller: caller,
    testCase: windowsRedCase,
    recordName: 'caller-restored-windows-37.jsonl',
  );
  _assertBuildAllCase(
    result: windowsRestored,
    fixture: fixture,
    testCase: windowsRedCase,
  );

  caller.writeAsStringSync(
    _removeBuildAllAndroidExitCheck(callerSource),
    flush: true,
  );
  final androidRedCase = _BuildAllCase(
    label: 'Android red mutation',
    switches: const ['-Android'],
    children: [android(_CallerBehavior.exit, 37)],
    expectedSuccess: const [],
    expectedFailure: const ['Android'],
    expectedExitCode: 37,
  );
  final androidRed = await _runBuildAllCaller(
    powerShell: powerShell,
    fixture: fixture,
    caller: caller,
    testCase: androidRedCase,
    recordName: 'caller-red-android-37.jsonl',
  );
  _assertRecordedCallerChildren(
    result: androidRed,
    fixture: fixture,
    expectedChildren: androidRedCase.children,
  );
  QualificationFailure? androidDetected;
  try {
    _assertBuildAllCase(
      result: androidRed,
      fixture: fixture,
      testCase: androidRedCase,
    );
  } on QualificationFailure catch (error) {
    androidDetected = error;
  }
  final androidRedOutput = androidRed.process.stdout as String;
  if (androidDetected == null ||
      androidRed.process.exitCode != 0 ||
      !androidRedOutput.contains('Succeeded: Android')) {
    throw const QualificationFailure(
      'The Android red mutation did not reproduce false success and exit 0.',
    );
  }
  stdout.writeln(
    'PASS red proof build_all Android exit check: false Android success and '
    'caller exit 0 were detected.',
  );

  caller.writeAsBytesSync(callerBytes, flush: true);
  final androidRestored = await _runBuildAllCaller(
    powerShell: powerShell,
    fixture: fixture,
    caller: caller,
    testCase: androidRedCase,
    recordName: 'caller-restored-android-37.jsonl',
  );
  _assertBuildAllCase(
    result: androidRestored,
    fixture: fixture,
    testCase: androidRedCase,
  );
  if (!_sameBytes(caller.readAsBytesSync(), callerBytes) ||
      !_sameBytes(productionCaller.readAsBytesSync(), callerBytes)) {
    throw const QualificationFailure(
      'The checked-in build_all bytes were not preserved exactly.',
    );
  }
  _assertSafeCallerScratch(fixture);
  stdout.writeln(
    'PASS build_all caller qualification: ${cases.length} platform-neutral '
    'Linux PowerShell cases, 2 red proofs, and 2 byte-exact restored checks. '
    'This does not qualify native Windows builds.',
  );
}

void _assertSafeCallerScratch(Directory fixture) {
  const allowedFiles = {
    'pubspec.yaml',
    'scripts/build_all.ps1',
    'scripts/build_windows.ps1',
    'scripts/build_android.ps1',
    'caller-case-0.jsonl',
    'caller-case-1.jsonl',
    'caller-case-2.jsonl',
    'caller-case-3.jsonl',
    'caller-case-4.jsonl',
    'caller-case-5.jsonl',
    'caller-case-6.jsonl',
    'caller-case-7.jsonl',
    'caller-red-windows-37.jsonl',
    'caller-restored-windows-37.jsonl',
    'caller-red-android-37.jsonl',
    'caller-restored-android-37.jsonl',
  };
  const allowedDirectories = {'scripts'};
  for (final entity in fixture.listSync(recursive: true, followLinks: false)) {
    final relative = entity.path
        .substring(fixture.path.length + 1)
        .replaceAll('\\', '/');
    if (entity is Directory && allowedDirectories.contains(relative)) {
      continue;
    }
    if (entity is File && allowedFiles.contains(relative)) continue;
    throw QualificationFailure('Unsafe caller scratch content: $relative.');
  }
}

Future<_CallerResult> _runBuildAllCaller({
  required String powerShell,
  required Directory fixture,
  required File caller,
  required _BuildAllCase testCase,
  required String recordName,
}) async {
  final recordFile = File('${fixture.path}/$recordName');
  if (recordFile.existsSync()) recordFile.deleteSync();
  final process = await Process.run(
    powerShell,
    [
      '-NoLogo',
      '-NoProfile',
      '-NonInteractive',
      '-File',
      caller.absolute.path,
      ...testCase.switches,
    ],
    workingDirectory: fixture.path,
    environment: {
      'UNBOUND_QUALIFICATION_CALLER_OUTPUT': recordFile.absolute.path,
      'UNBOUND_QUALIFICATION_WINDOWS_BEHAVIOR': _callerBehaviorName(
        _behaviorFor(testCase, 'Windows'),
      ),
      'UNBOUND_QUALIFICATION_WINDOWS_EXIT': '${_exitFor(testCase, 'Windows')}',
      'UNBOUND_QUALIFICATION_ANDROID_BEHAVIOR': _callerBehaviorName(
        _behaviorFor(testCase, 'Android'),
      ),
      'UNBOUND_QUALIFICATION_ANDROID_EXIT': '${_exitFor(testCase, 'Android')}',
    },
    includeParentEnvironment: false,
  );
  return _CallerResult(process: process, recordFile: recordFile);
}

_CallerBehavior _behaviorFor(_BuildAllCase testCase, String platform) {
  for (final child in testCase.children) {
    if (child.platform == platform) return child.behavior;
  }
  return _CallerBehavior.exit;
}

int _exitFor(_BuildAllCase testCase, String platform) {
  for (final child in testCase.children) {
    if (child.platform == platform) return child.exitCode;
  }
  return 0;
}

String _callerBehaviorName(_CallerBehavior behavior) => switch (behavior) {
  _CallerBehavior.exit => 'exit',
  _CallerBehavior.returnNormally => 'return',
  _CallerBehavior.throwError => 'throw',
};

void _assertBuildAllCase({
  required _CallerResult result,
  required Directory fixture,
  required _BuildAllCase testCase,
}) {
  _assertRecordedCallerChildren(
    result: result,
    fixture: fixture,
    expectedChildren: testCase.children,
  );
  if (result.process.exitCode != testCase.expectedExitCode) {
    throw QualificationFailure(
      '${testCase.label}: expected caller exit ${testCase.expectedExitCode}, '
      'got ${result.process.exitCode}.',
    );
  }

  final outputLines = const LineSplitter()
      .convert(result.process.stdout as String)
      .map((line) => line.trim())
      .toList();
  _assertSummaryLine(
    outputLines: outputLines,
    prefix: 'Succeeded:',
    platforms: testCase.expectedSuccess,
    label: testCase.label,
  );
  _assertSummaryLine(
    outputLines: outputLines,
    prefix: 'Failed:',
    platforms: testCase.expectedFailure,
    label: testCase.label,
  );
}

void _assertRecordedCallerChildren({
  required _CallerResult result,
  required Directory fixture,
  required List<_CallerChild> expectedChildren,
}) {
  if (!result.recordFile.existsSync()) {
    throw QualificationFailure(
      'No harmless build_all child ran. stderr: '
      '${(result.process.stderr as String).trim()}',
    );
  }
  final lines = result.recordFile.readAsLinesSync();
  if (lines.length != expectedChildren.length) {
    throw QualificationFailure(
      'Expected ${expectedChildren.length} build_all child calls, but found '
      '${lines.length}.',
    );
  }
  for (var index = 0; index < lines.length; index++) {
    final recorded = _RecordedInvocation.parse(lines[index]);
    final expected = expectedChildren[index];
    if (recorded.identity != _callerRecorderIdentity) {
      throw const QualificationFailure(
        'The build_all child identity is wrong.',
      );
    }
    if (recorded.script != expected.script.absolute.path) {
      throw QualificationFailure(
        'Expected ${expected.platform} child, got ${recorded.script}.',
      );
    }
    if (recorded.workingDirectory != fixture.absolute.path) {
      throw QualificationFailure(
        'build_all used the wrong working directory: '
        '${recorded.workingDirectory}.',
      );
    }
    if (!_sameStrings(recorded.arguments, expected.arguments)) {
      throw QualificationFailure(
        'Wrong ${expected.platform} arguments: '
        '${jsonEncode(recorded.arguments)}.',
      );
    }
  }
}

void _assertSummaryLine({
  required List<String> outputLines,
  required String prefix,
  required List<String> platforms,
  required String label,
}) {
  final matching = outputLines
      .where((line) => line.startsWith(prefix))
      .toList();
  if (platforms.isEmpty) {
    if (matching.isNotEmpty) {
      throw QualificationFailure('$label: unexpected "$prefix" summary.');
    }
    return;
  }
  final expected = '$prefix ${platforms.join(', ')}';
  if (matching.length != 1 || matching.single != expected) {
    throw QualificationFailure(
      '$label: expected summary "$expected", got ${jsonEncode(matching)}.',
    );
  }
}

Future<_WrapperResult> _runWrapper({
  required String powerShell,
  required Directory fixture,
  required File wrapper,
  required String caseName,
  required bool nativePreference,
  required int recorderExitCode,
  required String recordName,
}) async {
  final recordFile = File('${fixture.path}/$recordName');
  if (recordFile.existsSync()) recordFile.deleteSync();

  final dartDirectory = File(Platform.resolvedExecutable).parent.path;
  final separator = Platform.isWindows ? ';' : ':';
  final parentPath = Platform.environment['PATH'] ?? '';
  final process = await Process.run(
    powerShell,
    const [
      '-NoLogo',
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      _invokeWrapperCommand,
    ],
    workingDirectory: fixture.path,
    environment: {
      ...Platform.environment,
      'PATH': '$dartDirectory$separator$parentPath',
      'UNBOUND_QUALIFICATION_WRAPPER': wrapper.absolute.path,
      'UNBOUND_QUALIFICATION_CASE': caseName,
      'UNBOUND_QUALIFICATION_NATIVE_PREFERENCE': '$nativePreference',
      'UNBOUND_QUALIFICATION_RECORDER_OUTPUT': recordFile.absolute.path,
      'UNBOUND_QUALIFICATION_RECORDER_EXIT': '$recorderExitCode',
    },
  );
  return _WrapperResult(process: process, recordFile: recordFile);
}

Future<void> _expectRedProof({
  required String label,
  required String powerShell,
  required Directory fixture,
  required File wrapper,
  required File recorder,
  required String caseName,
  required bool nativePreference,
  required List<String> expectedArguments,
  required int recorderExitCode,
  required String recordName,
}) async {
  final result = await _runWrapper(
    powerShell: powerShell,
    fixture: fixture,
    wrapper: wrapper,
    caseName: caseName,
    nativePreference: nativePreference,
    recorderExitCode: recorderExitCode,
    recordName: recordName,
  );
  QualificationFailure? detected;
  try {
    _assertInvocation(
      result: result,
      fixture: fixture,
      recorder: recorder,
      expectedArguments: expectedArguments,
      expectedExitCode: recorderExitCode,
    );
  } on QualificationFailure catch (error) {
    detected = error;
  }
  if (detected == null) {
    throw QualificationFailure('The $label mutation was not detected.');
  }
  stdout.writeln('PASS red proof $label: ${detected.message}');
}

void _assertInvocation({
  required _WrapperResult result,
  required Directory fixture,
  required File recorder,
  required List<String> expectedArguments,
  required int expectedExitCode,
}) {
  if (!result.recordFile.existsSync()) {
    throw QualificationFailure(
      'The harmless recorder did not run. stderr: '
      '${(result.process.stderr as String).trim()}',
    );
  }
  final lines = result.recordFile.readAsLinesSync();
  if (lines.length != 1) {
    throw QualificationFailure(
      'Expected one recorder call, but found ${lines.length}.',
    );
  }
  final recorded = _RecordedInvocation.parse(lines.single);
  if (recorded.identity != _recorderIdentity) {
    throw const QualificationFailure('The recorder identity is wrong.');
  }
  if (recorded.script != recorder.absolute.path) {
    throw QualificationFailure(
      'The wrong Dart target ran: ${recorded.script}.',
    );
  }
  if (recorded.workingDirectory != fixture.absolute.path) {
    throw QualificationFailure(
      'The wrapper used the wrong working directory: '
      '${recorded.workingDirectory}.',
    );
  }
  if (!_sameStrings(recorded.arguments, expectedArguments)) {
    throw QualificationFailure(
      'Wrong Dart arguments. Expected ${jsonEncode(expectedArguments)}, got '
      '${jsonEncode(recorded.arguments)}.',
    );
  }
  if (result.process.exitCode != expectedExitCode) {
    throw QualificationFailure(
      'Wrong wrapper exit. Expected $expectedExitCode, got '
      '${result.process.exitCode}.',
    );
  }
}

bool _sameStrings(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

bool _sameBytes(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

int _occurrences(String source, String pattern) {
  var count = 0;
  var start = 0;
  while (true) {
    final found = source.indexOf(pattern, start);
    if (found < 0) return count;
    count++;
    start = found + pattern.length;
  }
}

String _removeNativePreferenceFix(String source) {
  const line = r'        $PSNativeCommandUseErrorActionPreference = $false';
  final marker = RegExp('${RegExp.escape(line)}(?:\r\n|\n)');
  if (marker.allMatches(source).length != 1) {
    throw const QualificationFailure(
      'Could not make the native-preference red-proof copy.',
    );
  }
  return source.replaceFirst(marker, '');
}

String _removeBuildAllWindowsExitCheck(String source) =>
    _removeBuildAllExitCheck(source, 'Windows');

String _removeBuildAllAndroidExitCheck(String source) =>
    _removeBuildAllExitCheck(source, 'Android');

String _removeBuildAllExitCheck(String source, String platform) {
  final newline = source.contains('\r\n') ? '\r\n' : '\n';
  final exitVariable = '\$${platform}ExitCode';
  final guarded = [
    '        $exitVariable = \$LASTEXITCODE',
    '        if ($exitVariable -ne 0) {',
    '            Write-Host "$platform build failed with exit code '
        '$exitVariable." -ForegroundColor Red',
    '            \$Failed += "$platform"',
    r'            if ($OverallExitCode -eq 0) {',
    '                \$OverallExitCode = $exitVariable',
    r'            }',
    r'        } else {',
    '            \$Success += "$platform"',
    r'        }',
  ].join(newline);
  if (_occurrences(source, guarded) != 1) {
    throw QualificationFailure(
      'Could not make the build_all $platform exit-check red-proof copy.',
    );
  }
  return source.replaceFirst(guarded, '        \$Success += "$platform"');
}
