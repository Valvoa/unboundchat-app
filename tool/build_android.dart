// SPDX-License-Identifier: MIT
// Build Android artifacts and archive them, cross-platform.
//
// This is the one Android build implementation. scripts/build_android.ps1 is
// only a thin launcher for callers that use PowerShell. The project root is
// resolved from this script's own location; a test asserts no absolute path
// creeps in.
//
//   dart run tool/build_android.dart --release   # APK + AAB, the store build
//   dart run tool/build_android.dart --bundle    # AAB only
//   dart run tool/build_android.dart --debug     # unobfuscated debug APK
//   dart run tool/build_android.dart --all       # all three
//
// Every child process is judged by its exit code, never by output shape —
// the rule tool/quality_gate.dart established after a scenario runner spent
// weeks reporting success for builds that never ran.
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/hermes_build_settings.dart';

import 'prepare_android_plugins.dart';
import 'release_inputs.dart';

const internalStagingDefinesRelativePath = 'config/staging.json';

const _invalidBuildArgumentsMessage =
    'Invalid Android build arguments. Use build flags and exactly one optional '
    '--hermes-environment=<off|staging|production>.';

/// Parsed `--flag` selection for one invocation.
class BuildSelection {
  const BuildSelection({
    required this.debug,
    required this.release,
    required this.bundle,
    required this.skipSentryUpload,
    this.safetyMode = 'store',
    this.apkOnly = false,
    this.hermesEnvironment = HermesBuildEnvironment.off,
    this.distribution = 'play',
    this.externalSigning = false,
    this.guestAdmission = false,
  });

  /// Parse CLI arguments, defaulting to a debug build when none select one.
  factory BuildSelection.fromArguments(List<String> arguments) {
    bool? guestAdmission;
    var debug = false;
    var release = false;
    var bundle = false;
    var skipSentryUpload = false;
    var safetyMode = 'store';
    var apkOnly = false;
    var hermesEnvironment = HermesBuildEnvironment.off;
    var sawHermesEnvironment = false;
    var distribution = 'play';
    var sawDistribution = false;
    var externalSigning = false;

    for (final argument in arguments) {
      if (argument.startsWith('--guest-admission=')) {
        if (guestAdmission != null ||
            !const ['true', 'false'].contains(argument.substring(18))) {
          throw const FormatException(_invalidBuildArgumentsMessage);
        }
        guestAdmission = argument.substring(18) == 'true';
        continue;
      }
      if (argument.startsWith('--distribution=')) {
        if (sawDistribution ||
            !const ['play', 'foss'].contains(argument.substring(15))) {
          throw const FormatException('Invalid Android distribution.');
        }
        sawDistribution = true;
        distribution = argument.substring(15);
        continue;
      }
      if (argument.startsWith('--hermes-environment=')) {
        if (sawHermesEnvironment) {
          throw const FormatException(_invalidBuildArgumentsMessage);
        }
        sawHermesEnvironment = true;
        final parsed = HermesBuildEnvironment.tryParse(
          argument.substring('--hermes-environment='.length),
        );
        if (parsed == null) {
          throw const FormatException(_invalidBuildArgumentsMessage);
        }
        hermesEnvironment = parsed;
        continue;
      }
      switch (argument) {
        case '--external-signing':
          externalSigning = true;
        case '--safety-mode=direct':
          safetyMode = 'direct';
        case '--safety-mode=store':
          safetyMode = 'store';
        case '--apk-only':
          apkOnly = true;
        case '--debug':
          debug = true;
        case '--release':
          release = true;
        case '--bundle':
          bundle = true;
        case '--all':
          debug = true;
          release = true;
          bundle = true;
        case '--skip-sentry-upload':
          skipSentryUpload = true;
        default:
          throw const FormatException(_invalidBuildArgumentsMessage);
      }
    }

    if (!debug && !release && !bundle) {
      debug = true;
    }
    if (apkOnly && (!release || debug || bundle)) {
      throw const FormatException(_invalidBuildArgumentsMessage);
    }
    if (safetyMode == 'direct' && (bundle || (release && !apkOnly))) {
      throw const FormatException('An Android AAB must use store safety mode.');
    }
    validateDistributionSelection(
      distribution: distribution,
      externalSigning: externalSigning,
      debug: debug,
      release: release,
      bundle: bundle,
      apkOnly: apkOnly,
      safetyMode: safetyMode,
      hermesEnvironment: hermesEnvironment,
      skipSentryUpload: skipSentryUpload,
    );
    return BuildSelection(
      debug: debug,
      release: release,
      bundle: bundle,
      skipSentryUpload: skipSentryUpload,
      safetyMode: safetyMode,
      apkOnly: apkOnly,
      hermesEnvironment: hermesEnvironment,
      distribution: distribution,
      externalSigning: externalSigning,
      guestAdmission: guestAdmission ?? false,
    );
  }

  final bool guestAdmission;
  final String distribution;
  final bool externalSigning;
  final bool debug;
  final bool release;
  final bool bundle;
  final bool skipSentryUpload;
  final String safetyMode;
  final bool apkOnly;
  final HermesBuildEnvironment hermesEnvironment;

  /// Whether this invocation produces a release artifact.
  bool get producesShippableArtifact => release || bundle;
}

/// FOSS has one explicit unsigned APK route. It never inherits Play services.
void validateDistributionSelection({
  required String distribution,
  required bool externalSigning,
  required bool debug,
  required bool release,
  required bool bundle,
  required bool apkOnly,
  required String safetyMode,
  required HermesBuildEnvironment hermesEnvironment,
  required bool skipSentryUpload,
}) {
  if (!const ['play', 'foss'].contains(distribution) ||
      distribution == 'play' && externalSigning) {
    throw const FormatException('Android distribution/signing mismatch.');
  }
  if (distribution == 'foss' &&
      (!externalSigning ||
          debug ||
          !release ||
          bundle ||
          !apkOnly ||
          safetyMode != 'store' ||
          skipSentryUpload ||
          hermesEnvironment == HermesBuildEnvironment.staging)) {
    throw const FormatException(
      'FOSS requires --release --apk-only --external-signing. '
      'Play signing, staging, debug and Sentry inputs are refused.',
    );
  }
}

/// Check the selected package graph before any compiler, signing or upload work.
void validateAndroidDistribution(String root, String distribution) {
  final marker = File('$root/.unbound-build-profile.json');
  if (distribution == 'play' && !marker.existsSync()) return;
  if (!marker.existsSync() ||
      (jsonDecode(marker.readAsStringSync()) as Map)['profile'] !=
          distribution) {
    throw const BuildFailure('Android distribution/profile mismatch.');
  }
  final result = Process.runSync(Platform.isWindows ? 'python' : 'python3', [
    'tool/build_flavor.py',
    '--profile=$distribution',
    '--check-stage',
    root,
  ], workingDirectory: root);
  if (result.exitCode != 0) {
    throw const BuildFailure('Android distribution/profile validation failed.');
  }
  if (distribution == 'foss') {
    for (final path in [
      'android/key.properties',
      'android/app/google-services.json',
      'android/app/src/internalStaging/google-services.json',
      'scripts/.sentryconfig',
    ]) {
      if (File('$root/$path').existsSync()) {
        throw const BuildFailure(
          'FOSS refuses Play signing, Firebase and Sentry inputs.',
        );
      }
    }
  }
}

/// One Flutter packaging target selected by the Android build command.
enum AndroidBuildTarget { debugApk, releaseApk, appBundle }

/// Maps the two Android dimensions to the exact Flutter variant spelling.
String androidFlutterFlavor(
  String backendFlavor, {
  String distribution = 'play',
}) => switch ((distribution, backendFlavor)) {
  ('play', 'public') => 'playPublic',
  ('play', 'internalStaging') => 'playInternalStaging',
  ('foss', 'public') => 'fossPublic',
  _ => throw const FormatException('Android distribution/backend mismatch.'),
};

/// A selected target paired with settings already checked for its audience.
final class AndroidBuildTargetPlan {
  const AndroidBuildTargetPlan._({
    required this.target,
    required this.hermesSettings,
    required this.safetyMode,
    required this.distribution,
  });

  final String distribution;
  String get flutterFlavor => androidFlutterFlavor(
    hermesSettings.flutterFlavor,
    distribution: distribution,
  );
  List<String> get flutterArguments => [
    '--flavor',
    flutterFlavor,
    ...hermesSettings.dartDefineArguments,
  ];

  final AndroidBuildTarget target;
  final HermesBuildSettings hermesSettings;
  final String safetyMode;
}

/// A side-effect-free, fully validated Android build plan.
final class AndroidBuildPlan {
  const AndroidBuildPlan._({required this.selection, required this.targets});

  factory AndroidBuildPlan.resolve(
    BuildSelection selection, {
    BackendBuildProfile? backendProfile,
    String? definesFilePath,
  }) {
    validateDistributionSelection(
      distribution: selection.distribution,
      externalSigning: selection.externalSigning,
      debug: selection.debug,
      release: selection.release,
      bundle: selection.bundle,
      apkOnly: selection.apkOnly,
      safetyMode: selection.safetyMode,
      hermesEnvironment: selection.hermesEnvironment,
      skipSentryUpload: selection.skipSentryUpload,
    );
    final targets = <AndroidBuildTargetPlan>[];

    void add(AndroidBuildTarget target, HermesArtifactClass artifact) {
      targets.add(
        AndroidBuildTargetPlan._(
          target: target,
          distribution: selection.distribution,
          safetyMode: selection.safetyMode,
          hermesSettings: HermesBuildSettings.resolve(
            environment: selection.hermesEnvironment,
            guestAdmission: selection.guestAdmission,
            artifact: artifact,
            backendProfile: backendProfile,
            definesFilePath: definesFilePath,
          ),
        ),
      );
    }

    if (selection.debug) {
      add(
        AndroidBuildTarget.debugApk,
        selection.hermesEnvironment == HermesBuildEnvironment.staging
            ? HermesArtifactClass.internal
            : HermesArtifactClass.development,
      );
    }
    if (selection.release) {
      add(AndroidBuildTarget.releaseApk, HermesArtifactClass.store);
    }
    if ((selection.release && !selection.apkOnly) || selection.bundle) {
      add(AndroidBuildTarget.appBundle, HermesArtifactClass.store);
    }

    return AndroidBuildPlan._(
      selection: selection,
      targets: List.unmodifiable(targets),
    );
  }

  final BuildSelection selection;
  final List<AndroidBuildTargetPlan> targets;
}

/// The `version:` line of pubspec.yaml, split into its two halves.
class PubspecVersion {
  const PubspecVersion(this.version, this.buildNumber);

  /// Parse `version: 1.5.91+476` out of pubspec source.
  factory PubspecVersion.parse(String pubspecSource) {
    final match = RegExp(
      r'^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$',
      multiLine: true,
    ).firstMatch(pubspecSource);
    if (match == null) {
      throw const FormatException(
        'pubspec.yaml has no `version: <x.y.z>+<build>` line. Refusing to '
        'guess a version for a release artifact.',
      );
    }
    return PubspecVersion(match.group(1)!, match.group(2)!);
  }

  final String version;
  final String buildNumber;

  @override
  String toString() => '$version+$buildNumber';
}

/// Sentry upload configuration read from `scripts/.sentryconfig`.
class SentryConfig {
  const SentryConfig({
    required this.org,
    required this.project,
    required this.authToken,
    this.url,
  });

  /// Parse the `KEY=VALUE` config file.
  ///
  /// Tolerates CRLF: the file is edited on Windows, and a trailing `\r` on
  /// SENTRY_AUTH_TOKEN produces an authentication failure whose message says
  /// nothing about line endings.
  factory SentryConfig.parse(String source) {
    final values = <String, String>{};
    for (final rawLine in source.split('\n')) {
      final line = rawLine.replaceAll('\r', '').trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final separator = line.indexOf('=');
      if (separator <= 0) continue;
      var value = line.substring(separator + 1).trim();
      if (value.length >= 2 &&
          ((value.startsWith('"') && value.endsWith('"')) ||
              (value.startsWith("'") && value.endsWith("'")))) {
        value = value.substring(1, value.length - 1);
      }
      values[line.substring(0, separator).trim()] = value;
    }

    final missing = <String>[
      for (final key in ['SENTRY_ORG', 'SENTRY_PROJECT', 'SENTRY_AUTH_TOKEN'])
        if ((values[key] ?? '').isEmpty) key,
    ];
    if (missing.isNotEmpty) {
      throw FormatException(
        'Sentry config is missing required value(s): ${missing.join(', ')}',
      );
    }

    final url = values['SENTRY_URL'];
    return SentryConfig(
      org: values['SENTRY_ORG']!,
      project: values['SENTRY_PROJECT']!,
      authToken: values['SENTRY_AUTH_TOKEN']!,
      url: (url == null || url.isEmpty) ? null : url,
    );
  }

  final String org;
  final String project;
  final String authToken;
  final String? url;

  /// Global flags that precede every sentry-cli subcommand.
  List<String> get globalArguments => url == null ? const [] : ['--url', url!];
}

/// Thrown when a build step fails; carries the message already printed.
class BuildFailure implements Exception {
  const BuildFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Filesystem operations used by the obfuscated Android build contract.
///
/// Keeping this boundary injectable lets tests reproduce Flutter's cached
/// snapshot behavior without invoking Gradle or mutating real build outputs.
abstract interface class AndroidBuildFileSystem {
  /// Whether [path] names an existing file.
  bool fileExists(String path);

  /// Whether [path] names an existing directory.
  bool directoryExists(String path);

  /// Deletes the file at [path].
  void deleteFile(String path);

  /// Returns every file below [path].
  Iterable<String> listFilesRecursively(String path);

  /// Reads the bytes of [path].
  List<int> readFileBytes(String path);

  /// Returns the last-modified time of [path].
  DateTime fileModified(String path);
}

final class _LocalAndroidBuildFileSystem implements AndroidBuildFileSystem {
  const _LocalAndroidBuildFileSystem();

  @override
  void deleteFile(String path) => File(path).deleteSync();

  @override
  bool directoryExists(String path) => Directory(path).existsSync();

  @override
  bool fileExists(String path) => File(path).existsSync();

  @override
  DateTime fileModified(String path) => File(path).lastModifiedSync();

  @override
  Iterable<String> listFilesRecursively(String path) sync* {
    for (final entity in Directory(
      path,
    ).listSync(recursive: true, followLinks: false)) {
      if (entity is File) yield entity.path;
    }
  }

  @override
  List<int> readFileBytes(String path) => File(path).readAsBytesSync();
}

/// Process boundary used by an obfuscated Flutter build.
typedef FlutterBuildRunner =
    Future<void> Function(String projectRoot, List<String> arguments);

/// Side-effecting half of an already validated Android build.
typedef AndroidBuildExecutor = Future<void> Function(AndroidBuildPlan plan);

typedef BackendProfileLoader = BackendBuildProfile Function(String path);

/// Qualifies a built FOSS APK; throws [BuildFailure] when it must not ship.
typedef FossArtifactChecker =
    Future<void> Function({
      required String projectRoot,
      required String apkPath,
    });

/// Process boundary of the FOSS artifact qualification.
typedef FossCheckProcessRunner =
    Future<ProcessResult> Function(
      String executable,
      List<String> arguments, {
      required String workingDirectory,
      required Map<String, String> environment,
      required bool runInShell,
    });

/// Boundary for locating the installed Sentry command.
typedef SentryCliResolver = Future<String> Function(String projectRoot);

/// One early Sentry check shared by every shippable target in a build.
typedef SentryPreflight =
    Future<SentryUploadContext> Function(
      String projectRoot,
      SentryCliResolver cliResolver,
    );

/// Injectable build boundary used by orchestration tests.
typedef AndroidBuildTargetExecutor =
    Future<void> Function({
      required String projectRoot,
      required AndroidBuildTargetPlan target,
      required String symbolDirApk,
      required String symbolDirAab,
    });

/// Injectable upload boundary used to prove one preflight feeds all targets.
typedef SentrySymbolsUploader =
    Future<void> Function({
      required SentryUploadContext context,
      required String projectRoot,
      required String symbolPath,
      required String variantLabel,
    });

/// Whether an SDK launcher should use the host shell.
///
/// Flutter can be exposed as a batch launcher on Windows. This matches the
/// repository quality gate while keeping argument lists structured.
bool sdkCommandNeedsShell({bool? isWindows}) => isWindows ?? Platform.isWindows;

Future<void> main(List<String> arguments) async {
  try {
    await runAndroidBuild(arguments);
  } on FormatException catch (error) {
    stderr.writeln('ERROR: ${error.message}');
    exitCode = 2;
  } on HermesBuildSettingsException catch (error) {
    stderr.writeln('ERROR: ${error.safeMessage}');
    exitCode = 2;
  } on BackendBuildProfileException catch (error) {
    stderr.writeln('ERROR: ${error.safeMessage}');
    exitCode = 2;
  } on FileSystemException {
    stderr.writeln('ERROR: The Android backend profile file is unavailable.');
    exitCode = 2;
  } on ReleaseInputFailure catch (error) {
    stderr.writeln('ERROR: ${error.message}');
    exitCode = 1;
  } on BuildFailure catch (error) {
    stderr.writeln('ERROR: ${error.message}');
    exitCode = 1;
  }
}

/// Parses and validates all targets before allowing build work to begin.
Future<void> runAndroidBuild(
  List<String> arguments, {
  AndroidBuildExecutor executor = executeAndroidBuildPlan,
  String? projectRoot,
  BackendProfileLoader profileLoader = _loadPinnedBackendProfile,
}) {
  final selection = BuildSelection.fromArguments(arguments);
  final root = Directory(projectRoot ?? _resolveProjectRoot()).absolute.path;
  validateAndroidDistribution(root, selection.distribution);
  BackendBuildProfile? profile;
  var definesFilePath = '$root/config/production.json';
  if (selection.hermesEnvironment == HermesBuildEnvironment.staging) {
    definesFilePath = '$root/$internalStagingDefinesRelativePath';
    profile = profileLoader(definesFilePath);
  }
  profile ??= BackendBuildProfile.validateDefinesFile(
    File(definesFilePath).readAsStringSync(),
    flutterAppFlavor: BackendBuildProfile.publicFlutterFlavor,
  );
  final plan = AndroidBuildPlan.resolve(
    selection,
    backendProfile: profile,
    definesFilePath: definesFilePath,
  );
  return executor(plan);
}

BackendBuildProfile _loadPinnedBackendProfile(String path) {
  return BackendBuildProfile.validateDefinesFile(
    File(path).readAsStringSync(),
    flutterAppFlavor: BackendBuildProfile.internalStagingFlutterFlavor,
  );
}

/// Release input preparation boundary; no command-line bypass is provided.
typedef AndroidReleaseInputsPreparer =
    Future<ReleaseInputs> Function(String root);

Future<ReleaseInputs> _prepareAndroidReleaseInputs(String root) =>
    prepareReleaseInputs(
      projectRoot: root,
      stage: Directory('$root/build/release-inputs'),
    );

/// Executes a validated plan after checking every upload prerequisite once.
Future<void> executeAndroidBuildPlan(
  AndroidBuildPlan plan, {
  String? projectRoot,
  SentryPreflight sentryPreflight = preflightSentryUpload,
  SentryCliResolver sentryCliResolver = resolveSentryCli,
  AndroidBuildTargetExecutor targetExecutor = buildAndroidTarget,
  SentrySymbolsUploader sentryUploader = uploadSentrySymbols,
  AndroidReleaseInputsPreparer releaseInputsPreparer =
      _prepareAndroidReleaseInputs,
  FossArtifactChecker fossArtifactChecker = checkFossArtifact,
}) async {
  final selection = plan.selection;
  final root = projectRoot ?? _resolveProjectRoot();
  final version = PubspecVersion.parse(
    File('$root/pubspec.yaml').readAsStringSync(),
  );

  // A store artifact must never carry the verification-only crash probe. The
  // tool accepts no --dart-define at all, so the only way one could arrive is
  // the environment; refuse rather than ship probe tiles to Play.
  if (selection.producesShippableArtifact &&
      Platform.environment.containsKey('CRASH_PROBE')) {
    throw const BuildFailure(
      'CRASH_PROBE is set in the environment. Refusing to build a shippable '
      'artifact that could contain the verification-only crash probe.',
    );
  }

  final uploadContext =
      selection.distribution == 'play' &&
          selection.producesShippableArtifact &&
          !selection.skipSentryUpload
      ? await sentryPreflight(root, sentryCliResolver)
      : null;

  Future<void> execute() => _executePreparedAndroidBuildPlan(
    plan: plan,
    root: root,
    version: version,
    uploadContext: uploadContext,
    targetExecutor: targetExecutor,
    sentryUploader: sentryUploader,
    fossArtifactChecker: fossArtifactChecker,
  );
  if (!selection.producesShippableArtifact) return execute();
  final inputs = await releaseInputsPreparer(root);
  // Generated plugin paths and package_config keep using this build-private
  // cache. Keep it and checkout ownership through process exit; the next
  // locked preparation selects a fresh cache before pruning this one.
  await inputs.run(execute);
}

Future<void> _executePreparedAndroidBuildPlan({
  required AndroidBuildPlan plan,
  required String root,
  required PubspecVersion version,
  required SentryUploadContext? uploadContext,
  required AndroidBuildTargetExecutor targetExecutor,
  required SentrySymbolsUploader sentryUploader,
  required FossArtifactChecker fossArtifactChecker,
}) async {
  final selection = plan.selection;
  stdout.writeln('Building UnboundChat v$version for Android...');

  final symbolDirApk = Directory('$root/build/symbols/android/apk')
    ..createSync(recursive: true);
  final symbolDirAab = Directory('$root/build/symbols/android/aab')
    ..createSync(recursive: true);
  final archiveBase =
      Platform.environment['UNBOUND_RELEASE_OUTPUT_ROOT'] ?? '$root/releases';
  // A Play release scans its whole version directory. Keep unsigned FOSS
  // output outside that tree so it cannot enter Play receipts or publication.
  final archiveRoot = selection.distribution == 'foss'
      ? '$archiveBase/foss'
      : archiveBase;
  final releaseDir = Directory('$archiveRoot/v${version.version}/android')
    ..createSync(recursive: true);

  for (final target in plan.targets) {
    stdout.writeln(
      'Building Android ${target.flutterFlavor} ${target.target.name}...',
    );
    await targetExecutor(
      projectRoot: root,
      target: target,
      symbolDirApk: symbolDirApk.path,
      symbolDirAab: symbolDirAab.path,
    );
    final output = androidArtifactOutputPath(root, target);
    if (selection.distribution == 'play') {
      _copy(
        androidArtifactOutputPath(root, target, nativeVariant: true),
        output,
      );
    } else {
      // Qualify before archiving: a refused APK never reaches releases/.
      await fossArtifactChecker(projectRoot: root, apkPath: output);
    }
    _copy(
      output,
      androidArchiveOutputPath(
        releaseDir.path,
        version,
        target,
        safetyMode: selection.safetyMode,
      ),
    );
    if (target.target == AndroidBuildTarget.debugApk ||
        selection.distribution == 'foss') {
      continue;
    }
    final apk = target.target == AndroidBuildTarget.releaseApk;
    final symbols = apk ? symbolDirApk.path : symbolDirAab.path;
    final label = apk ? 'APK' : 'AAB';
    _archiveSymbols(
      symbols,
      '${releaseDir.path}/symbols/${apk ? 'apk' : 'aab'}',
    );
    if (uploadContext == null) {
      _printSkippedSentryUpload(label);
    } else {
      await sentryUploader(
        context: uploadContext,
        projectRoot: root,
        symbolPath: symbols,
        variantLabel: label,
      );
    }
  }

  stdout
    ..writeln('\nAndroid build complete.')
    ..writeln('  Archives in: ${releaseDir.path}');
}

/// Published Play paths stay stable even though Gradle's variant names changed.
String androidArtifactOutputPath(
  String root,
  AndroidBuildTargetPlan target, {
  bool nativeVariant = false,
}) {
  final flavor = nativeVariant || target.distribution == 'foss'
      ? target.flutterFlavor
      : target.hermesSettings.flutterFlavor;
  final lowerFlavor = flavor.toLowerCase();
  final bundleFlavor = nativeVariant || target.distribution == 'foss'
      ? '${target.distribution}-${target.hermesSettings.flutterFlavor.toLowerCase()}'
      : lowerFlavor;
  return switch (target.target) {
    AndroidBuildTarget.debugApk =>
      '$root/build/app/outputs/flutter-apk/app-$lowerFlavor-debug.apk',
    AndroidBuildTarget.releaseApk =>
      '$root/build/app/outputs/flutter-apk/app-$lowerFlavor-release.apk',
    AndroidBuildTarget.appBundle =>
      '$root/build/app/outputs/bundle/${flavor}Release/'
          'app-$bundleFlavor-release.aab',
  };
}

/// Archive names consumed by release.dart and the published download channel.
String androidArchiveOutputPath(
  String releaseDirectory,
  PubspecVersion version,
  AndroidBuildTargetPlan target, {
  String safetyMode = 'store',
}) {
  final staging =
      target.hermesSettings.environment == HermesBuildEnvironment.staging;
  if (target.distribution == 'foss') {
    return '$releaseDirectory/UnboundChat-$version-foss-unsigned.apk';
  }
  return switch (target.target) {
    AndroidBuildTarget.debugApk =>
      staging
          ? '$releaseDirectory/UnboundChat-${version.version}-internal-staging-debug.apk'
          : '$releaseDirectory/UnboundChat-${version.version}-debug.apk',
    AndroidBuildTarget.releaseApk =>
      '$releaseDirectory/UnboundChat-$version-$safetyMode.apk',
    AndroidBuildTarget.appBundle =>
      '$releaseDirectory/UnboundChat-$version-play.aab',
  };
}

/// Runs `tool/check_foss_artifact.py` on the built APK, the build directory
/// and a freshly resolved Gradle runtime graph, as the F-Droid recipe does.
///
/// Both children are judged by exit code. Any failure refuses the release.
Future<void> checkFossArtifact({
  required String projectRoot,
  required String apkPath,
  FossCheckProcessRunner processRunner = _runFossCheckProcess,
  bool? isWindows,
}) async {
  final windows = isWindows ?? Platform.isWindows;
  stdout.writeln('  Checking the FOSS APK for denied SDKs...');
  final environment = {...?currentReleaseInputs?.environment};
  final gradle = await processRunner(
    '$projectRoot/android/gradlew${windows ? '.bat' : ''}',
    const [
      '--no-daemon',
      '--max-workers=2',
      '-PunboundDistribution=foss',
      '-PunboundExternalSigning=true',
      ':app:dependencies',
      '--configuration',
      'fossPublicReleaseRuntimeClasspath',
    ],
    workingDirectory: '$projectRoot/android',
    environment: environment,
    runInShell: windows,
  );
  if (gradle.exitCode != 0) {
    stderr.writeln(gradle.stderr);
    throw BuildFailure(
      'FOSS artifact check could not resolve the Gradle runtime graph '
      '(exit ${gradle.exitCode}). The FOSS APK was not archived.',
    );
  }
  const graph = 'build/foss-runtime-dependencies.txt';
  File('$projectRoot/$graph')
    ..createSync(recursive: true)
    ..writeAsStringSync('${gradle.stdout}');
  final check = await processRunner(
    windows ? 'python' : 'python3',
    [
      'tool/check_foss_artifact.py',
      '--build-dir',
      'build',
      '--gradle-graph',
      graph,
      '--artifact',
      apkPath,
    ],
    workingDirectory: projectRoot,
    environment: environment,
    runInShell: false,
  );
  stdout.write(check.stdout);
  stderr.write(check.stderr);
  if (check.exitCode != 0) {
    throw BuildFailure(
      'FOSS artifact check failed (exit ${check.exitCode}); see the FAIL '
      'lines above. The FOSS APK was not archived.',
    );
  }
}

Future<ProcessResult> _runFossCheckProcess(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  required Map<String, String> environment,
  required bool runInShell,
}) => Process.run(
  executable,
  arguments,
  workingDirectory: workingDirectory,
  environment: environment,
  runInShell: runInShell,
);

void _printSkippedSentryUpload(String variantLabel) {
  stdout.writeln(
    '  Sentry: upload skipped by --skip-sentry-upload ($variantLabel)',
  );
}

/// Runs one target using the same compiler boundary as the production tool.
Future<void> buildAndroidTarget({
  required String projectRoot,
  required AndroidBuildTargetPlan target,
  required String symbolDirApk,
  required String symbolDirAab,
  AndroidBuildFileSystem fileSystem = const _LocalAndroidBuildFileSystem(),
  FlutterBuildRunner flutterRunner = runAndroidFlutterBuild,
  DateTime Function() clock = DateTime.now,
}) async {
  if (target.distribution == 'foss') {
    await flutterRunner(projectRoot, [
      'build',
      'apk',
      '--release',
      '--no-pub',
      '--dart-define=UNBOUND_AI_SAFETY_POLICY=store',
      ...target.flutterArguments,
    ]);
    return;
  }
  switch (target.target) {
    case AndroidBuildTarget.debugApk:
      await flutterRunner(projectRoot, [
        'build',
        'apk',
        '--debug',
        ...target.flutterArguments,
      ]);
    case AndroidBuildTarget.releaseApk:
      await buildObfuscatedAndroidTarget(
        projectRoot: projectRoot,
        target: 'apk',
        symbolDir: symbolDirApk,
        backendProfile: target.hermesSettings.backendProfile,
        hermesEnvironment: target.hermesSettings.environment,
        guestAdmission: target.hermesSettings.guestAdmission,
        safetyMode: target.safetyMode,
        fileSystem: fileSystem,
        flutterRunner: flutterRunner,
        clock: clock,
      );
    case AndroidBuildTarget.appBundle:
      await buildObfuscatedAndroidTarget(
        projectRoot: projectRoot,
        target: 'appbundle',
        symbolDir: symbolDirAab,
        backendProfile: target.hermesSettings.backendProfile,
        hermesEnvironment: target.hermesSettings.environment,
        guestAdmission: target.hermesSettings.guestAdmission,
        safetyMode: target.safetyMode,
        fileSystem: fileSystem,
        flutterRunner: flutterRunner,
        clock: clock,
      );
  }
}

/// Resolve the repository root from this script's own location.
///
/// Never a hardcoded absolute path: the PowerShell original pinned one
/// developer's Windows home directory, which is why it could not run here.
String _resolveProjectRoot() {
  final scriptDir = File.fromUri(Platform.script).parent;
  final root = scriptDir.parent;
  if (!File('${root.path}/pubspec.yaml').existsSync()) {
    throw BuildFailure(
      'Could not locate the project root from ${Platform.script}.',
    );
  }
  return root.path;
}

/// Builds one obfuscated Android packaging target and requires a fresh map.
Future<void> buildObfuscatedAndroidTarget({
  required String projectRoot,
  required String target,
  required String symbolDir,
  HermesBuildEnvironment hermesEnvironment = HermesBuildEnvironment.off,
  bool guestAdmission = false,
  String safetyMode = 'store',
  String? manifestPublicKey,
  BackendBuildProfile? backendProfile,
  AndroidBuildFileSystem fileSystem = const _LocalAndroidBuildFileSystem(),
  FlutterBuildRunner flutterRunner = runAndroidFlutterBuild,
  DateTime Function() clock = DateTime.now,
}) async {
  final hermesSettings = HermesBuildSettings.resolve(
    backendProfile:
        backendProfile ??
        BackendBuildProfile.validateDefinesFile(
          File('$projectRoot/config/production.json').readAsStringSync(),
          flutterAppFlavor: BackendBuildProfile.publicFlutterFlavor,
        ),
    environment: hermesEnvironment,
    guestAdmission: guestAdmission,
    artifact: HermesArtifactClass.store,
  );
  final map = '$symbolDir/obfuscation.map.json';
  final previous = fileSystem.fileExists(map)
      ? _MapFingerprint.fromFile(fileSystem, map)
      : null;
  if (previous != null) fileSystem.deleteFile(map);

  _invalidateAndroidReleaseSnapshot(projectRoot, fileSystem);
  final buildStartedAt = clock().toUtc();

  await flutterRunner(projectRoot, [
    'build',
    target,
    '--release',
    '--obfuscate',
    '--split-debug-info=$symbolDir',
    '--extra-gen-snapshot-options=--save-obfuscation-map=$map',
    '--dart-define=UNBOUND_AI_SAFETY_POLICY=$safetyMode',
    // The app reads its self-update source from its own define, so a build
    // can choose the safety text without becoming the website APK.
    if (safetyMode == 'direct') '--dart-define=UNBOUND_UPDATE_SOURCE=direct',
    ...directManifestBuildDefines(
      safetyMode,
      manifestPublicKey ??
          Platform.environment['UNBOUNDCHAT_UPDATE_MANIFEST_PUBLIC_KEY'],
    ),
    '--flavor',
    androidFlutterFlavor(hermesSettings.flutterFlavor),
    ...hermesSettings.dartDefineArguments,
  ]);

  if (!fileSystem.fileExists(map)) {
    throw BuildFailure(
      'Obfuscation map not found at $map. The app ships obfuscated, so '
      'without it every crash report symbolicates to renamed identifiers.',
    );
  }

  final current = _MapFingerprint.fromFile(fileSystem, map);
  final modifiedDuringBuild = !current.modifiedAt.isBefore(buildStartedAt);
  final contentChanged =
      previous != null && current.contentHash != previous.contentHash;
  if (!modifiedDuringBuild && !contentChanged) {
    throw BuildFailure(
      'Obfuscation map at $map was not refreshed by this build. The app ships '
      'obfuscated, so a stale map cannot be used to symbolicate it.',
    );
  }
}

/// Adds the pinned update key only to APKs distributed outside Google Play.
List<String> directManifestBuildDefines(String safetyMode, String? publicKey) {
  if (safetyMode != 'direct' || publicKey == null || publicKey.isEmpty) {
    return const [];
  }
  if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(publicKey)) {
    throw const BuildFailure('Direct update manifest public key is invalid.');
  }
  return ['--dart-define=UNBOUNDCHAT_UPDATE_MANIFEST_PUBLIC_KEY=$publicKey'];
}

final class _MapFingerprint {
  const _MapFingerprint({required this.modifiedAt, required this.contentHash});

  factory _MapFingerprint.fromFile(
    AndroidBuildFileSystem fileSystem,
    String path,
  ) => _MapFingerprint(
    modifiedAt: fileSystem.fileModified(path).toUtc(),
    contentHash: _hashBytes(fileSystem.readFileBytes(path)),
  );

  final DateTime modifiedAt;
  final int contentHash;
}

int _hashBytes(List<int> bytes) {
  var hash = 0x811c9dc5;
  for (final byte in bytes) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return hash;
}

void _invalidateAndroidReleaseSnapshot(
  String projectRoot,
  AndroidBuildFileSystem fileSystem,
) {
  // Gradle's Flutter release task uses this depfile as an output. Removing it
  // makes the task run even when APK and AAB packaging share every other
  // release output.
  final gradleDepfile =
      '$projectRoot/build/app/intermediates/flutter/playPublicRelease/'
      'flutter_build.d';
  if (fileSystem.fileExists(gradleDepfile)) {
    fileSystem.deleteFile(gradleDepfile);
  }

  // Flutter's inner build system does not declare the obfuscation map as an
  // AOT output. Its stamp can therefore call gen_snapshot up-to-date after the
  // destination changes or after the old map above is removed. Invalidating
  // only release AOT stamps preserves the kernel and all unrelated targets.
  final flutterBuildRoot = '$projectRoot/.dart_tool/flutter_build';
  if (!fileSystem.directoryExists(flutterBuildRoot)) return;
  final releaseAotStamp = RegExp(
    r'(?:^|[\\/])android_aot_release_android-[^\\/]+\.stamp$',
  );
  for (final path in fileSystem.listFilesRecursively(flutterBuildRoot)) {
    if (releaseAotStamp.hasMatch(path)) fileSystem.deleteFile(path);
  }
}

/// Prepares the matching plugin registrant before invoking Flutter without pub.
Future<void> runAndroidFlutterBuild(
  String projectRoot,
  List<String> arguments, {
  Future<void> Function(String, {required bool releaseMode}) pluginPreparer =
      prepareAndroidPlugins,
  FlutterBuildRunner commandRunner = _flutter,
}) async {
  await pluginPreparer(
    projectRoot,
    releaseMode: arguments.contains('--release'),
  );
  await commandRunner(projectRoot, [
    ...arguments,
    if (!arguments.contains('--no-pub')) '--no-pub',
  ]);
}

Future<void> _flutter(String projectRoot, List<String> arguments) async {
  stdout.writeln('  \$ flutter ${arguments.join(' ')}');
  final process = await Process.start(
    currentReleaseInputs?.flutterExecutable ?? 'flutter',
    arguments,
    workingDirectory: projectRoot,
    environment: {
      ...?currentReleaseInputs?.environment,
      if (arguments.contains('fossPublic')) ...{
        'ORG_GRADLE_PROJECT_unboundDistribution': 'foss',
        'ORG_GRADLE_PROJECT_unboundExternalSigning': 'true',
      },
    },
    mode: ProcessStartMode.inheritStdio,
    runInShell: sdkCommandNeedsShell(),
  );
  final code = await process.exitCode;
  if (code != 0) {
    throw BuildFailure('flutter ${arguments.join(' ')} failed (exit $code).');
  }
}

void _copy(String from, String to) {
  final source = File(from);
  if (!source.existsSync()) {
    throw BuildFailure('Expected build output missing: $from');
  }
  Directory(File(to).parent.path).createSync(recursive: true);
  source.copySync(to);
  final megabytes = (source.lengthSync() / (1024 * 1024)).toStringAsFixed(1);
  stdout.writeln('  -> $to (${megabytes}MB)');
}

void _archiveSymbols(String symbolDir, String destination) {
  final target = Directory(destination);
  if (target.existsSync()) target.deleteSync(recursive: true);
  target.createSync(recursive: true);
  for (final entity in Directory(symbolDir).listSync(recursive: true)) {
    if (entity is! File) continue;
    final relative = entity.path.substring(symbolDir.length + 1);
    final copy = File('$destination/$relative');
    copy.parent.createSync(recursive: true);
    entity.copySync(copy.path);
  }
  stdout.writeln('  symbols archived to: $destination');
}

/// Sentry values and command resolved before any artifact work begins.
final class SentryUploadContext {
  const SentryUploadContext({
    required this.config,
    required this.cli,
    required this.runInShell,
  });

  final SentryConfig config;
  final String cli;
  final bool runInShell;
}

/// Reads upload settings and locates the required command once per build.
Future<SentryUploadContext> preflightSentryUpload(
  String projectRoot,
  SentryCliResolver cliResolver,
) async {
  final configFile = File('$projectRoot/scripts/.sentryconfig');
  if (!configFile.existsSync()) {
    throw BuildFailure(
      'Sentry upload requires ${configFile.path}. Copy '
      'scripts/.sentryconfig.template and fill it in, or pass '
      '--skip-sentry-upload for an intentional local-only build.',
    );
  }
  final config = SentryConfig.parse(configFile.readAsStringSync());
  final cli = await cliResolver(projectRoot);
  return SentryUploadContext(
    config: config,
    cli: cli,
    runInShell: sdkCommandNeedsShell(),
  );
}

/// Uploads all required symbol forms with an already checked context.
Future<void> uploadSentrySymbols({
  required SentryUploadContext context,
  required String projectRoot,
  required String symbolPath,
  required String variantLabel,
  SentryUploadProcessRunner processRunner = _runSentryUploadProcess,
}) async {
  final config = context.config;

  stdout.writeln('  Uploading debug symbols to Sentry ($variantLabel)...');
  final environment = {'SENTRY_AUTH_TOKEN': config.authToken};

  Future<void> upload(List<String> arguments, String failureMessage) =>
      _runChecked(
        context.cli,
        arguments,
        projectRoot,
        environment,
        failureMessage,
        runInShell: context.runInShell,
        processRunner: processRunner,
      );

  final scoped = [
    ...config.globalArguments,
    'debug-files',
    'upload',
    '--org',
    config.org,
    '--project',
    config.project,
  ];

  await upload([...scoped, symbolPath], 'Dart symbol upload failed');
  await upload([
    ...scoped,
    '$symbolPath/obfuscation.map.json',
  ], 'Dart obfuscation map upload failed');

  // Native (NDK) symbols make a SIGABRT or an engine access violation
  // symbolicable. Absent on a build that produced no native libs.
  final nativeLibs = Directory(
    '$projectRoot/build/app/intermediates/merged_native_libs/playPublicRelease/'
    'mergePlayPublicReleaseNativeLibs/out/lib',
  );
  if (nativeLibs.existsSync()) {
    await upload([...scoped, nativeLibs.path], 'Native symbol upload failed');
  } else {
    stdout.writeln('    native libs directory not found, skipping');
  }

  // R8/ProGuard renames Java and Kotlin frames; without this mapping a
  // platform-channel or plugin crash is unreadable. Required, like the map.
  final mapping = File(
    '$projectRoot/build/app/outputs/mapping/playPublicRelease/mapping.txt',
  );
  if (!mapping.existsSync()) {
    throw BuildFailure('ProGuard mapping not found at ${mapping.path}');
  }
  await upload([
    ...config.globalArguments,
    'upload-proguard',
    '--org',
    config.org,
    '--project',
    config.project,
    mapping.path,
  ], 'ProGuard mapping upload failed');

  stdout.writeln('  Sentry upload complete ($variantLabel)');
}

/// Process boundary used only while locating sentry-cli.
typedef SentryCliProcessRunner =
    Future<ProcessResult> Function(
      String executable,
      List<String> arguments, {
      String? workingDirectory,
      required bool runInShell,
    });

Future<ProcessResult> _runSentryCliProcess(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  required bool runInShell,
}) => Process.run(
  executable,
  arguments,
  workingDirectory: workingDirectory,
  runInShell: runInShell,
);

bool _localFileExists(String path) => File(path).existsSync();

/// Locate an installed sentry-cli without downloading or provisioning it.
Future<String> resolveSentryCli(
  String projectRoot, {
  bool? isWindows,
  bool Function(String path) fileExists = _localFileExists,
  SentryCliProcessRunner processRunner = _runSentryCliProcess,
}) async {
  final windows = isWindows ?? Platform.isWindows;
  const pathCommandName = 'sentry-cli';
  final vendoredExecutableName = windows ? 'sentry-cli.exe' : pathCommandName;
  final lookupCommand = windows ? 'where.exe' : 'which';
  ProcessResult? onPath;
  try {
    onPath = await processRunner(lookupCommand, [
      pathCommandName,
    ], runInShell: false);
  } on ProcessException catch (error) {
    stdout.writeln(
      '  ${error.executable} is unavailable; checking repo-local sentry-cli.',
    );
  }
  if (onPath?.exitCode == 0 && onPath?.stdout is String) {
    for (final line in (onPath!.stdout as String).split(RegExp(r'[\r\n]+'))) {
      final candidate = line.trim();
      if (candidate.isNotEmpty && fileExists(candidate)) return candidate;
    }
  }

  final vendoredPath =
      '$projectRoot/.dart_tool/pub/bin/sentry_dart_plugin/'
      '$vendoredExecutableName';
  if (fileExists(vendoredPath)) return vendoredPath;

  throw BuildFailure(
    'Sentry upload requires sentry-cli on PATH or the existing repo-local '
    'executable at $vendoredPath. Install it first '
    '(npm i -g @sentry/cli), or pass --skip-sentry-upload for an intentional '
    'local-only build.',
  );
}

/// Process boundary for Sentry uploads.
typedef SentryUploadProcessRunner =
    Future<ProcessResult> Function(
      String executable,
      List<String> arguments, {
      required String workingDirectory,
      required Map<String, String> environment,
      required bool runInShell,
    });

Future<ProcessResult> _runSentryUploadProcess(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  required Map<String, String> environment,
  required bool runInShell,
}) => Process.run(
  executable,
  arguments,
  workingDirectory: workingDirectory,
  environment: environment,
  runInShell: runInShell,
);

Future<void> _runChecked(
  String executable,
  List<String> arguments,
  String workingDirectory,
  Map<String, String> environment,
  String failureMessage, {
  required bool runInShell,
  required SentryUploadProcessRunner processRunner,
}) async {
  final result = await processRunner(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: environment,
    runInShell: runInShell,
  );
  if (result.exitCode != 0) {
    stderr
      ..writeln(result.stdout)
      ..writeln(result.stderr);
    throw BuildFailure('$failureMessage (exit ${result.exitCode}).');
  }
}
