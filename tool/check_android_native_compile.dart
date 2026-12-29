// SPDX-License-Identifier: MIT
// Bounded Android native compile and preview handoff JVM tests. No release
// credentials or package.
import 'dart:io';

import 'package:path/path.dart' as p;

import 'prepare_android_plugins.dart';
import 'android_native_workspace.dart';

const _boundedGradleArguments = [
  '-Ptarget-platform=android-arm64',
  '-Pkotlin.compiler.execution.strategy=in-process',
  '--no-daemon',
  '--max-workers=2',
  '-Dorg.gradle.jvmargs=-Xmx2048m -XX:MaxMetaspaceSize=768m',
];

/// Bounded public release-mode compile, with real release plugin dependencies.
const androidNativeCompileArguments = [
  ':app:verifyPublicReleaseNativeCompile',
  '-PunboundNativeCompileVerification=true',
  ..._boundedGradleArguments,
];

/// Play public debug JVM tests that read the Dart preview handoff capture.
const androidPreviewHandoffTestArguments = [
  ':app:testPlayPublicDebugUnitTest',
  '--tests',
  'com.marko.unboundchat.hermes.HermesPreviewOptOutTest',
  // Gradle does not track the Dart-written capture as a test task input.
  '--rerun',
  ..._boundedGradleArguments,
];

/// Installs missing ignored wrapper files from the configured Flutter SDK.
///
/// The checked-in distribution properties remain authoritative. Existing
/// regular wrapper files are preserved; links are refused. Flutter's normal
/// build launcher uses the same SDK cache for wrapper initialization.
File prepareAndroidCompileWrapper(Directory root, Directory flutterSdk) {
  const paths = ['gradlew', 'gradlew.bat', 'gradle/wrapper/gradle-wrapper.jar'];
  final cache = p.join(flutterSdk.path, 'bin/cache/artifacts/gradle_wrapper');
  final sources = {
    for (final relative in paths) relative: File(p.join(cache, relative)),
  };
  for (final source in sources.values) {
    if (FileSystemEntity.typeSync(source.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException(
        'Flutter wrapper cache is unavailable; run flutter precache --android.',
        source.path,
      );
    }
  }
  for (final entry in sources.entries) {
    final destination = File(p.join(root.path, 'android', entry.key));
    final type = FileSystemEntity.typeSync(
      destination.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.file) continue;
    if (type != FileSystemEntityType.notFound) {
      throw FileSystemException(
        'Wrapper must be a regular file.',
        destination.path,
      );
    }
    destination.parent.createSync(recursive: true);
    entry.value.copySync(destination.path);
  }
  return File(
    p.join(
      root.path,
      'android',
      Platform.isWindows ? 'gradlew.bat' : 'gradlew',
    ),
  );
}

/// Both selectors run the complete verification graph. Unknown selectors fail.
List<String> androidNativeCompileArgumentsFor(List<String> selectors) {
  if (selectors.isEmpty ||
      (selectors.length == 1 && selectors.single == '--isolated')) {
    return androidNativeCompileArguments;
  }
  throw const FormatException(
    'Usage: dart run tool/check_android_native_compile.dart '
    '[--isolated | --preview-handoff-tests]',
  );
}

/// Runs the native check using the SDK already selected by Flutter pub get.
///
/// `--preview-handoff-tests` runs in the checkout itself: the JVM test reads
/// the capture the Dart handoff test wrote under the checkout's `build/`.
Future<void> main(List<String> arguments) async {
  final previewHandoffTests =
      arguments.length == 1 && arguments.single == '--preview-handoff-tests';
  final List<String> gradleArguments;
  try {
    gradleArguments = previewHandoffTests
        ? androidPreviewHandoffTestArguments
        : androidNativeCompileArgumentsFor(arguments);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 64;
    return;
  }
  final isolated = arguments.contains('--isolated');
  final check = previewHandoffTests
      ? 'preview handoff tests'
      : 'native compile';
  var root = File.fromUri(Platform.script).parent.parent;
  try {
    final sdk = resolvedAndroidFlutterSdk(root.path);
    if (isolated) {
      final scratch = Directory(
        p.join(root.path, 'build/android-native-workspaces'),
      )..createSync(recursive: true);
      final owner = scratch.createTempSync('compile-');
      final workspace = Directory(p.join(owner.path, 'project'));
      stdout.writeln('Android native workspace: ${owner.path}');
      prepareAndroidNativeWorkspace(root, workspace, sdk);
      root = workspace;
    }
    final wrapper = prepareAndroidCompileWrapper(root, sdk);
    // The debug test variant needs the debug plugin registrant.
    await prepareAndroidPlugins(root.path, releaseMode: !previewHandoffTests);
    final process = await Process.start(
      Platform.isWindows ? wrapper.path : 'bash',
      [if (!Platform.isWindows) wrapper.path, ...gradleArguments],
      workingDirectory: p.join(root.path, 'android'),
      runInShell: Platform.isWindows,
      mode: ProcessStartMode.inheritStdio,
    );
    exitCode = await process.exitCode;
  } on FileSystemException catch (error) {
    stderr.writeln('Android $check setup failed: ${error.message}');
    exitCode = 1;
  } on FormatException catch (error) {
    stderr.writeln('Android $check setup failed: ${error.message}');
    exitCode = 1;
  } on ProcessException catch (error) {
    stderr.writeln('Android $check could not start: ${error.message}');
    exitCode = 1;
  }
}
