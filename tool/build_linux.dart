// SPDX-License-Identifier: MIT
// Build and archive Linux packages for the Ubuntu 24.04 and Fedora 43 floors.
// Run: dart run tool/build_linux.dart --debug (trial) or --release (obfuscated).
// Add --hermes-environment=production to retain the production Hermes profile.
// Version changes follow AGENTS.md and are made before invoking this tool.
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/hermes_build_settings.dart';

import 'build_android.dart' show SentryConfig;
import 'linux_build_selection.dart';
import 'release_inputs.dart';

export 'linux_build_selection.dart' show LinuxBuildSelection;

const defaultLinuxToolchainImage =
    'localhost/unboundchat-linux-toolchain:24.04';

const cloudGrantPublicKeysDefine = 'UNBOUND_CLOUD_GRANT_PUBLIC_KEYS';

/// The grant trust anchors are validated separately from backend-owned fields.
BackendBuildProfile linuxBackendBuildProfile(String definesJson) {
  final values = Map<String, Object?>.of(
    decodeBackendBuildProfileJson(definesJson),
  )..remove(cloudGrantPublicKeysDefine);
  return BackendBuildProfile.fromValues(
    values,
    flutterAppFlavor: BackendBuildProfile.publicFlutterFlavor,
  );
}

/// Trust anchors must come from the operator, never from a test key or server
/// response. Only public verification keys are forwarded to the compiler.
String? linuxCloudGrantPublicKeys({
  required String definesJson,
  String? environmentValue,
}) {
  const message =
      'UNBOUND_CLOUD_GRANT_PUBLIC_KEYS, when supplied, must be a nonempty '
      'JSON map of production signing key IDs to 32-byte Ed25519 public keys '
      'in unpadded base64url, in the profile or build environment.';
  try {
    final profile = jsonDecode(definesJson) as Map;
    final raw = environmentValue ?? profile[cloudGrantPublicKeysDefine];
    if (raw == null) return null;
    final keys = raw is String ? jsonDecode(raw) : null;
    if (keys is! Map || keys.isEmpty) {
      throw const FormatException(message);
    }
    for (final entry in keys.entries) {
      if (entry.key is! String ||
          (entry.key as String).isEmpty ||
          entry.value is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(entry.value as String)) {
        throw const FormatException(message);
      }
      final value = entry.value as String;
      final bytes = base64Url.decode(base64Url.normalize(value));
      if (bytes.length != 32 ||
          base64UrlEncode(bytes).replaceAll('=', '') != value) {
        throw const FormatException(message);
      }
    }
    return jsonEncode(keys);
  } on FormatException {
    throw const FormatException(message);
  } on TypeError {
    throw const FormatException(message);
  }
}

/// A packaging-only trial must never relabel an older compiled application.
void validateLinuxBundleVersion(String identityJson, String version) {
  final identity = jsonDecode(identityJson);
  if (identity is! Map ||
      '${identity['version']}+${identity['build_number']}' != version) {
    throw const FormatException('Prepared Linux bundle version mismatch.');
  }
}

/// Native contracts need the same GTK/libsecret headers as the package build.
/// Keep them outside portable host discovery and fail on any missing toolchain.
Future<void> runLinuxNativeContracts({
  String toolchainImage = defaultLinuxToolchainImage,
  required String podman,
  required String flutter,
  required String pubCache,
  required String root,
  required Future<void> Function(String, List<String>) run,
}) => run(podman, [
  'run',
  '--rm',
  '--pull=never',
  '--network=none',
  '--userns=keep-id',
  '--cpus=2',
  '--memory=2g',
  '-v',
  '$flutter:$flutter:ro',
  '-v',
  '$pubCache:$pubCache:ro',
  '-v',
  '$root:$root',
  '-w',
  root,
  '-e',
  'PATH=$flutter/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
  '-e',
  'PUB_CACHE=$pubCache',
  toolchainImage,
  'python3',
  'tool/linux/native_tests/test_secure_storage_async.py',
]);

/// Collect libraries from the build toolchain, never from the host distro.
Future<void> runLinuxLibraryCollection({
  String toolchainImage = defaultLinuxToolchainImage,
  required String podman,
  required String root,
  required String bundle,
  required String libraries,
  required Future<void> Function(String, List<String>) run,
}) => run(podman, [
  'run',
  '--rm',
  '--pull=never',
  '--network=none',
  '--userns=keep-id',
  '--cpus=2',
  '--memory=2g',
  '-v',
  '$root:$root',
  // CI archives are outside the checkout, under RUNNER_TEMP. Mount only the
  // host-created staging directory so the collector can publish its output.
  '-v',
  '${File(libraries).parent.path}:${File(libraries).parent.path}',
  '-w',
  root,
  toolchainImage,
  'python3',
  'tool/linux_packaging/collect_libraries.py',
  '--bundle',
  bundle,
  '--output',
  libraries,
]);

/// Runs the real container invocation, allowing argument verification without
/// starting a container or compiling an application.
Future<void> runLinuxFlutterBuild({
  required LinuxBuildSelection selection,
  bool guestAdmission = false,
  String? cloudGrantPublicKeys,
  String toolchainImage = defaultLinuxToolchainImage,
  required String podman,
  required String flutter,
  required String pubCache,
  required String root,
  required String browserBundle,
  required String symbols,
  required Future<void> Function(String, List<String>) run,
}) => run(podman, [
  'run',
  '--rm',
  '--userns=keep-id',
  '--cpus=4',
  '--memory=10g',
  if (selection.localPackages) ...['--pull=never', '--network=none'],
  '-v',
  '$flutter:$flutter',
  '-v',
  '$pubCache:$pubCache',
  '-v',
  '$root:$root',
  '-w',
  root,
  '-e',
  'PUB_CACHE=$pubCache',
  '-e',
  'CMAKE_BUILD_PARALLEL_LEVEL=2',
  // Abort stalled Git transfers so the build can retry.
  '-e',
  'GIT_HTTP_LOW_SPEED_LIMIT=1000',
  '-e',
  'GIT_HTTP_LOW_SPEED_TIME=60',
  '-e',
  'UNBOUND_BROWSER_BUNDLE=$browserBundle',
  toolchainImage,
  if (!selection.localPackages) ...[
    'bash',
    '-ec',
    r'''
evidence=$1; shift
mkdir -p "$evidence"
export UNBOUND_SENTRY_NATIVE_SOURCE="$evidence/source"
'''
        'env ${_sentryNativeGitEnvironment.join(' ')} '
        r'''python3 -I tool/linux/verify_sentry_native.py "$UNBOUND_SENTRY_NATIVE_SOURCE" > "$evidence/sentry-native.txt"
exec "$@"
''',
    'bash',
    '$root/${_ubuntuSentryNativeDirectory(selection.release)}',
  ],
  '$flutter/bin/flutter',
  ..._linuxFlutterArguments(
    selection,
    guestAdmission,
    cloudGrantPublicKeys,
    symbols,
  ),
]);

String _ubuntuSentryNativeDirectory(bool release) =>
    'build/linux/x64/${release ? 'release' : 'debug'}/sentry-native';

// Only the reviewed source and submodules use anonymous GitHub HTTPS.
const _sentryNativeGitEnvironment = [
  'GIT_CONFIG_NOSYSTEM=1',
  'GIT_CONFIG_GLOBAL=/dev/null',
  'GIT_TERMINAL_PROMPT=0',
  'GIT_ALLOW_PROTOCOL=https',
  'GIT_CONFIG_COUNT=4',
  'GIT_CONFIG_KEY_0=http.proxy',
  'GIT_CONFIG_VALUE_0=http://127.0.0.1:1',
  'GIT_CONFIG_KEY_1=http.https://github.com/.proxy',
  'GIT_CONFIG_VALUE_1=',
  'GIT_CONFIG_KEY_2=http.followRedirects',
  'GIT_CONFIG_VALUE_2=false',
  'GIT_CONFIG_KEY_3=credential.helper',
  'GIT_CONFIG_VALUE_3=',
];

List<String> _linuxFlutterArguments(
  LinuxBuildSelection selection,
  bool guestAdmission,
  String? cloudGrantPublicKeys,
  String symbols,
) => [
  '--suppress-analytics',
  'build',
  'linux',
  selection.release ? '--release' : '--debug',
  '--no-pub',
  if (selection.release) ...[
    '--obfuscate',
    '--split-debug-info=$symbols',
    '--extra-gen-snapshot-options=--save-obfuscation-map=$symbols/obfuscation-map.json',
  ],
  ...selection.hermesSettings.dartDefineArguments,
  if (cloudGrantPublicKeys != null)
    '--dart-define=$cloudGrantPublicKeysDefine=$cloudGrantPublicKeys',
  if (guestAdmission) '--dart-define=UNBOUND_GUEST_ADMISSION=true',
  '--dart-define=UNBOUND_AI_SAFETY_POLICY=${selection.safetyMode}',
  if (selection.desktopConnectorClientId case final clientId?)
    '--dart-define=$desktopConnectorClientIdKey=$clientId',
];

/// Container directory for the Fedora step's read-only inputs. It lies outside
/// the project root: a mount target inside the work tree makes the container
/// runtime create the target's parents as container root (a host sub-uid), so
/// the build user cannot unpack beside them and the host cannot remove them.
const fedoraInputDirectory = '/fedora-input';

/// Fixed outcome tokens of the Fedora workspace removal.
enum FedoraCleanupOutcome {
  removed('removed'),
  removedAfterUnshare('removed_after_unshare'),
  failed('failed');

  const FedoraCleanupOutcome(this.token);

  final String token;
}

/// Removes the Fedora workspace and prints one content-free outcome line.
/// Files a container runtime created as its root belong to a host sub-uid;
/// only `podman unshare` can remove them. Throws when that also fails.
Future<void> removeFedoraWorkspace(
  Directory workspace, {
  required String podman,
  required Future<void> Function(String, List<String>) run,
  void Function(Directory directory)? delete,
  void Function(String message) log = print,
}) async {
  void report(FedoraCleanupOutcome outcome) => log(
    'linux_build.fedora_cleanup stage=fedora_workspace '
    'outcome=${outcome.token}',
  );
  if (!workspace.existsSync()) return;
  try {
    (delete ?? (directory) => directory.deleteSync(recursive: true))(workspace);
    report(FedoraCleanupOutcome.removed);
    return;
  } on PathAccessException {
    // Retried below inside the rootless user namespace.
  }
  try {
    await run(podman, ['unshare', 'rm', '-rf', workspace.path]);
    if (workspace.existsSync()) {
      throw StateError('The Fedora workspace survived podman unshare rm.');
    }
  } on Object {
    report(FedoraCleanupOutcome.failed);
    rethrow;
  }
  report(FedoraCleanupOutcome.removedAfterUnshare);
}

/// Compile RPM binaries in a fresh workspace with the release's exact SDK,
/// package configuration and browser inputs.
Future<void> _runFedoraRpmBuild({
  required LinuxBuildSelection selection,
  required bool guestAdmission,
  required String? cloudGrantPublicKeys,
  required String podman,
  required String flutter,
  required String pubCache,
  required String root,
  required String browserBundle,
  required String output,
  required Future<void> Function(String, List<String>) run,
}) async {
  const containerfile = 'tool/linux/Containerfile.fedora';
  final work = Directory('$output/work')..createSync();
  final provenance = Directory('$output/provenance')..createSync();
  final image = '${provenance.path}/image-id';
  final source = '$output/source.tar';
  const sourceInput = '$fedoraInputDirectory/source.tar';
  const browserInput = '$fedoraInputDirectory/browser';
  final symbols = '$root/.fedora-output/symbols';
  final sdkConfig = File('$output/flutter.gitconfig')
    ..writeAsStringSync('''
[core]
    repositoryformatversion = 0
    filemode = true
    bare = false
[remote "origin"]
    url = https://github.com/flutter/flutter.git
''');
  // Preserve the upstream-verified native inputs prepared by the Ubuntu build.
  const nativeCaches = [
    '.dart_tool/hooks_runner/shared',
    'build/linux/x64/release/plugins/super_native_extensions/'
        'cargokit_build/precompiled',
  ];
  await run('bash', [
    '-euo',
    'pipefail',
    '-c',
    r'source=$1; shift; git ls-files --cached -z -- '
        r"':!tool/linux/sentry_native_pin.json' | "
        r'tar -cf "$source" --null -T - "$@"',
    'bash',
    source,
    '--add-file=tool/linux/sentry_native_pin.json',
    '--add-file=.dart_tool/package_config.json',
    '--add-file=.dart_tool/package_graph.json',
    '--add-file=.flutter-plugins-dependencies',
    for (final path in nativeCaches)
      if (Directory('$root/$path').existsSync()) '--add-file=$path',
  ]);
  await run(podman, [
    'build',
    '--http-proxy=false',
    '--iidfile',
    image,
    '-f',
    containerfile,
    'tool/linux',
  ]);
  // package_config.json and the plugin list name the SDK and the pub cache by
  // host path, so those two keep their paths. A release pub cache lives under
  // build/release-inputs: create its mount point in the work tree as the build
  // user, so the runtime never creates sub-uid parents there. The retry clears
  // the work tree, so every attempt recreates them.
  Future<void> runInWork(String command, List<String> args) {
    for (final target in [flutter, pubCache]) {
      if (target.startsWith('$root/')) {
        Directory(
          '${work.path}${target.substring(root.length)}',
        ).createSync(recursive: true);
      }
    }
    return run(command, args);
  }

  await runWithFetchRetry(
    deps: work,
    build: () => runInWork('bash', [
      '-ec',
      // Resolve the freshly built image's immutable ID without tagging it.
      r'engine=$1; image=$(cat "$2"); shift 2; '
          r'while [ "$1" != -- ]; do args+=("$1"); shift; done; shift; '
          r'exec "$engine" "${args[@]}" "$image" "$@"',
      'bash',
      podman,
      image,
      'run',
      '--rm',
      '--pull=never',
      '--cgroups=split',
      '--http-proxy=false',
      '--userns=keep-id',
      '--cpus=4',
      '--memory=10g',
      // Flutter writes its SDK artifact lock, so use a disposable upper layer.
      '-v',
      '$flutter:$flutter:O',
      '-v',
      '${sdkConfig.path}:$flutter/.git/config:ro',
      '-v',
      '$pubCache:$pubCache:O',
      '-v',
      '$browserBundle:$browserInput:ro',
      '-v',
      '$source:$sourceInput:ro',
      // Preserve paths in package_config.json while isolating all build outputs.
      '-v',
      '${work.path}:$root',
      '-w',
      root,
      '-e',
      'PUB_CACHE=$pubCache',
      '-e',
      'CMAKE_BUILD_PARALLEL_LEVEL=2',
      for (final entry in _sentryNativeGitEnvironment) ...['-e', entry],
      '-e',
      'GIT_HTTP_LOW_SPEED_LIMIT=1000',
      '-e',
      'GIT_HTTP_LOW_SPEED_TIME=60',
      '-e',
      'UNBOUND_BROWSER_BUNDLE=$browserInput',
      '--',
      'bash',
      '-ec',
      r'''
output=$1; shift
tar -xf "$output/source.tar"
evidence="$PWD/.fedora-output"
mkdir -p "$evidence/provenance"
export UNBOUND_SENTRY_NATIVE_SOURCE="$PWD/.fedora-sentry/sentry-native"
python3 -I tool/linux/verify_sentry_native.py "$UNBOUND_SENTRY_NATIVE_SOURCE" > "$evidence/provenance/sentry-native.txt"
"$@"
symbols="$evidence/symbols"
if ! test -s "$symbols/obfuscation-map.json" ||
   ! compgen -G "$symbols/*.symbols" >/dev/null; then
  echo "Required Fedora Dart symbols or obfuscation map are missing." >&2
  exit 1
fi
native="$symbols/native"
mkdir -p "$native"
cd build/linux/x64/release
find plugins -type f -name '*.so' -exec cp --parents -t "$native" '{}' +
find _deps/sentry-native-build -type f \( -name libsentry.so -o -name crashpad_handler \) \
  -exec cp --parents -t "$native" '{}' +
cp --parents intermediates_do_not_run/unboundchat "$native"
# npm installs this launcher as a symlink. Materialize the verified entrypoint
# inside the container so the host can reject all links in the output.
playwright=bundle/data/browser/node_modules
cp --remove-destination "$playwright/playwright-core/cli.js" "$playwright/.bin/playwright-core"
cp bundle/data/browser/runtime-versions.json "$evidence/provenance/"
''',
      'bash',
      // The script's $1: the read-only directory that holds source.tar.
      fedoraInputDirectory,
      '$flutter/bin/flutter',
      ..._linuxFlutterArguments(
        selection,
        guestAdmission,
        cloudGrantPublicKeys,
        symbols,
      ),
    ]),
  );
  await run('python3', [
    'tool/linux_packaging/package.py',
    '--fedora-evidence',
    '${work.path}/.fedora-output',
    '--output',
    output,
  ]);
  await run('cp', [
    containerfile,
    'tool/release_toolchain_pins.json',
    'tool/linux/sentry_native_pin.json',
    provenance.path,
  ]);
}

/// Runs [build], retrying once after a failure with the partial CMake
/// FetchContent checkouts removed, so a network drop mid-clone cannot poison
/// the next attempt. A real compile error fails both attempts.
Future<void> runWithFetchRetry({
  required Future<void> Function() build,
  required Directory deps,
  void Function(String message) log = print,
}) async {
  try {
    await build();
  } on StateError catch (error) {
    log(
      'Linux build failed ($error); removing partial dependency fetches '
      'and retrying once.',
    );
    if (deps.existsSync()) {
      for (final entry in deps.listSync(followLinks: false)) {
        if (entry is Directory) entry.deleteSync(recursive: true);
      }
    }
    await build();
  }
}

Future<ProcessResult> _captureLinuxProcess(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  required Map<String, String> environment,
}) => Process.run(
  executable,
  arguments,
  workingDirectory: workingDirectory,
  environment: environment,
);

/// Drive the complete build lifecycle; injected boundaries never invoke real tools.
Future<void> main(
  List<String> arguments, {
  String? projectRoot,
  String? flutterSdk,
  Map<String, String>? environment,
  ReleaseInputProcessRunner? processRunner,
  Future<ReleaseInputs> Function(String root, String sdk)?
  releaseInputsPreparer,
}) async {
  final root = projectRoot ?? File.fromUri(Platform.script).parent.parent.path;
  final env = environment ?? Platform.environment;
  late LinuxBuildSelection selection;
  var guestAdmission = false;
  const noSymbolUploadFlag = '--no-symbol-upload';
  final noSymbolUpload = arguments.contains(noSymbolUploadFlag);
  String? cloudGrantPublicKeys;
  try {
    if (!Platform.isLinux) throw const FormatException(linuxBuildUsage);
    if (noSymbolUpload &&
        (!arguments.contains('--release') ||
            arguments.where((arg) => arg == noSymbolUploadFlag).length != 1)) {
      throw const FormatException(
        'Use --no-symbol-upload once with --release.',
      );
    }
    final guest = guestAdmissionBuildArguments(arguments);
    guestAdmission = guest.enabled;
    selection = LinuxBuildSelection.fromArguments(
      guest.arguments.where((arg) => arg != noSymbolUploadFlag).toList(),
      desktopConnectorClientId: env[desktopConnectorClientIdKey],
      requireDesktopConnectorClientId: true,
      profileLoader: () => linuxBackendBuildProfile(
        File('$root/config/production.json').readAsStringSync(),
      ),
    );
    cloudGrantPublicKeys = linuxCloudGrantPublicKeys(
      definesJson: File('$root/config/production.json').readAsStringSync(),
      environmentValue: env[cloudGrantPublicKeysDefine],
    );
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 2;
    return;
  } on BackendBuildProfileException catch (error) {
    stderr.writeln(error.safeMessage);
    exitCode = 2;
    return;
  } on FileSystemException {
    stderr.writeln('Build profile is unavailable.');
    exitCode = 2;
    return;
  }
  final release = selection.release;
  final mode = release ? 'release' : 'debug';
  final version = RegExp(
    r'^version: (\d+\.\d+\.\d+)\+(\d+)$',
    multiLine: true,
  ).firstMatch(File('$root/pubspec.yaml').readAsStringSync());
  if (version == null) {
    throw StateError('Invalid app version.');
  }
  final archiveRoot =
      env['UNBOUND_LINUX_ARCHIVE_ROOT'] ??
      (selection.localPackages
          ? '$root/build/linux-packages'
          : '$root/releases');
  final destination = Directory(
    '$archiveRoot/v${version[1]}/linux/$mode-${version[2]}',
  );
  if (destination.existsSync()) {
    throw StateError(
      'Archive already exists. Preserve it and use a new build version.',
    );
  }
  if (release && env['UNBOUND_RELEASE_ORCHESTRATED'] != '1') {
    final status = await (processRunner ?? _captureLinuxProcess)(
      'git',
      ['status', '--porcelain'],
      workingDirectory: root,
      environment: env,
    );
    if (status.exitCode != 0 || status.stdout.toString().trim().isNotEmpty) {
      throw StateError('Release builds require a clean committed source tree.');
    }
  }
  var sdk = flutterSdk != null
      ? Directory(flutterSdk)
      : File(Platform.resolvedExecutable).parent;
  while (!File('${sdk.path}/bin/flutter').existsSync()) {
    if (sdk.parent.path == sdk.path) {
      throw StateError('Run this tool with Dart from the pinned Flutter SDK.');
    }
    sdk = sdk.parent;
  }
  final flutter = sdk.path;
  var pubCache = env['PUB_CACHE'] ?? '${env['HOME']}/.pub-cache';
  final podman = env['PODMAN'] ?? 'podman';
  final toolchainImage =
      env['UNBOUND_LINUX_TOOLCHAIN_IMAGE'] ?? defaultLinuxToolchainImage;
  final stage = Directory(
    '$root/build/linux-browser-${DateTime.now().millisecondsSinceEpoch}',
  );
  final symbols = Directory('$root/build/symbols/linux');
  final bundle = Directory('$root/build/linux/x64/$mode/bundle');
  final sentry = release && !noSymbolUpload
      ? SentryConfig.parse(
          File(
            env['SENTRY_CONFIG'] ?? '$root/scripts/.sentryconfig',
          ).readAsStringSync(),
        )
      : null;
  final cli =
      env['SENTRY_CLI'] ??
      '$root/.dart_tool/pub/bin/sentry_dart_plugin/sentry-cli';
  if (sentry != null && !File(cli).existsSync()) {
    throw StateError('Provision sentry-cli before a release build.');
  }

  ReleaseInputs? releaseInputs;
  Directory? fedora;

  Future<void> run(
    String command,
    List<String> args, {
    Map<String, String>? environment,
  }) async {
    if (processRunner != null) {
      final result = await processRunner(
        command,
        args,
        workingDirectory: root,
        environment: {...env, ...?releaseInputs?.environment, ...?environment},
      );
      if (result.exitCode != 0) {
        throw StateError(
          'Linux build step failed with exit code ${result.exitCode}.',
        );
      }
      return;
    }
    final process = await Process.start(
      command,
      args,
      workingDirectory: root,
      environment: {...?releaseInputs?.environment, ...?environment},
      mode: ProcessStartMode.inheritStdio,
    );
    final result = await process.exitCode;
    if (result != 0) {
      throw StateError('Linux build step failed with exit code $result.');
    }
  }

  // True while an uncaught build failure is on its way to the caller.
  var failing = true;
  try {
    if (release) {
      releaseInputs = releaseInputsPreparer != null
          ? await releaseInputsPreparer(root, flutter)
          : await prepareReleaseInputs(
              projectRoot: root,
              sdk: flutter,
              stage: Directory('$root/build/release-inputs'),
            );
      pubCache = releaseInputs.pubCache;
    }
    await run('python3', ['tool/linux_packaging/package.py', '--check-tools']);
    final preparedBundle = selection.localPackages
        ? env['UNBOUND_LINUX_OFFLINE_BUNDLE']
        : null;
    if (preparedBundle != null) {
      validateLinuxBundleVersion(
        File(
          '$preparedBundle/data/flutter_assets/version.json',
        ).readAsStringSync(),
        '${version[1]}+${version[2]}',
      );
      await run('python3', [
        'tool/linux/verify_browser_runtime.py',
        '--bundle',
        '$preparedBundle/data/browser',
      ]);
      if (bundle.existsSync()) bundle.deleteSync(recursive: true);
      bundle.parent.createSync(recursive: true);
      await run('cp', ['-a', preparedBundle, bundle.path]);
      stdout.writeln(
        'Packaging verified existing bundle; Flutter compilation not requested.',
      );
    } else {
      if (selection.localPackages) {
        final browser = env['UNBOUND_LINUX_OFFLINE_BROWSER'];
        if (browser == null || !Directory(browser).existsSync()) {
          throw StateError(
            'Local packages require UNBOUND_LINUX_OFFLINE_BROWSER pointing to '
            'an already prepared, pinned browser bundle. No downloads are allowed.',
          );
        }
        await run('python3', [
          'tool/linux/verify_browser_runtime.py',
          '--bundle',
          browser,
        ]);
        await run('cp', ['-a', browser, stage.path]);
      } else {
        await run('python3', [
          'tool/linux/prepare_browser.py',
          '--output',
          stage.path,
          if (env['UNBOUND_CHROMIUM_RUNTIME'] case final runtime?) ...[
            '--chromium-runtime',
            runtime,
          ],
          if (env['UNBOUND_BROWSER_CACHE'] case final cache?) ...[
            '--cache',
            cache,
          ],
        ]);
        await run(podman, ['build', '-t', toolchainImage, 'tool/linux']);
      }
      await runLinuxNativeContracts(
        toolchainImage: toolchainImage,
        podman: podman,
        flutter: flutter,
        pubCache: pubCache,
        root: root,
        run: (command, args) => run(command, args),
      );
      // Exercise the real bundle policy only in the Linux packaging stage,
      // using the toolchain image that was just built. Portable unit discovery
      // does not require CMake or a container runtime.
      await run(
        'python3',
        [
          '-m',
          'unittest',
          'discover',
          '-s',
          'tool/linux/cmake_tests',
          '-p',
          'test_*.py',
        ],
        environment: {
          'PODMAN': podman,
          'UNBOUND_LINUX_TOOLCHAIN_IMAGE': toolchainImage,
        },
      );
      // Fresh outputs prevent a cached snapshot from supplying an old obfuscation map.
      if (bundle.existsSync()) {
        bundle.deleteSync(recursive: true);
      }
      // Flutter shares this directory between debug and release Linux builds.
      // Release asset generation does not remove a previous debug kernel.
      final assets = Directory('$root/build/flutter_assets');
      if (assets.existsSync()) assets.deleteSync(recursive: true);
      if (release) {
        if (symbols.existsSync()) symbols.deleteSync(recursive: true);
        symbols.createSync(recursive: true);
        final flutterBuild = Directory('$root/.dart_tool/flutter_build');
        if (flutterBuild.existsSync()) flutterBuild.deleteSync(recursive: true);
      }
      await runWithFetchRetry(
        deps: Directory('$root/build/linux/x64/$mode/_deps'),
        build: () => runLinuxFlutterBuild(
          selection: selection,
          guestAdmission: guestAdmission,
          cloudGrantPublicKeys: cloudGrantPublicKeys,
          toolchainImage: toolchainImage,
          podman: podman,
          flutter: flutter,
          pubCache: pubCache,
          root: root,
          browserBundle: stage.path,
          symbols: symbols.path,
          run: (command, args) => run(command, args),
        ),
      );
    }
    if (release) {
      final map = File('${symbols.path}/obfuscation-map.json');
      if (!map.existsSync() ||
          map.lengthSync() == 0 ||
          !symbols.listSync().any((file) => file.path.endsWith('.symbols'))) {
        throw StateError(
          'Required Dart symbols or obfuscation map are missing.',
        );
      }
      final nativeSymbols = Directory('${symbols.path}/native')..createSync();
      final nativeRoot = Directory('$root/build/linux/x64/release');
      for (final file
          in nativeRoot
              .listSync(recursive: true, followLinks: false)
              .whereType<File>()) {
        final relative = file.path.substring(nativeRoot.path.length + 1);
        if ((relative.startsWith('plugins/') && relative.endsWith('.so')) ||
            relative == 'intermediates_do_not_run/unboundchat') {
          final target = File('${nativeSymbols.path}/$relative');
          target.parent.createSync(recursive: true);
          file.copySync(target.path);
        }
      }
      fedora = Directory('$root/build').createTempSync('linux-fedora-');
      await _runFedoraRpmBuild(
        selection: selection,
        guestAdmission: guestAdmission,
        cloudGrantPublicKeys: cloudGrantPublicKeys,
        podman: podman,
        flutter: flutter,
        pubCache: pubCache,
        root: root,
        browserBundle: stage.path,
        output: fedora.path,
        run: (command, args) => run(command, args),
      );
      if (sentry != null) {
        await run(
          cli,
          [
            ...sentry.globalArguments,
            'debug-files',
            'upload',
            '--org',
            sentry.org,
            '--project',
            sentry.project,
            symbols.path,
            '${fedora.path}/symbols',
          ],
          environment: {'SENTRY_AUTH_TOKEN': sentry.authToken},
        );
      }
    }
    destination.parent.createSync(recursive: true);
    final pending = destination.parent.createTempSync('.linux-package-');
    try {
      if (!selection.localPackages) {
        await run('python3', [
          'tool/linux/package_deb.py',
          '--bundle',
          bundle.path,
          '--output',
          '${pending.path}/UnboundChat-${version[1]}+${version[2]}-amd64.deb',
          if (!release) '--diagnostic',
        ]);
        await run('cp', [
          '$root/${_ubuntuSentryNativeDirectory(release)}/sentry-native.txt',
          pending.path,
        ]);
      }
      final libraries = '${pending.path}/appimage-libraries';
      await runLinuxLibraryCollection(
        toolchainImage: toolchainImage,
        podman: podman,
        root: root,
        bundle: bundle.path,
        libraries: libraries,
        run: (command, args) => run(command, args),
      );
      if (fedora != null) {
        await run('python3', [
          'tool/linux_packaging/package.py',
          '--fedora-bundle',
          '${fedora.path}/work/build/linux/x64/release/bundle',
          '--output',
          pending.path,
        ]);
      }
      await run(
        'python3',
        [
          'tool/linux_packaging/package.py',
          if (selection.localPackages) ...[
            '--diagnostic-bundle',
            bundle.path,
          ] else ...[
            '--deb',
            '${pending.path}/UnboundChat-${version[1]}+${version[2]}-amd64.deb',
          ],
          '--output',
          pending.path,
          '--libraries',
          libraries,
        ],
        environment: {
          // Keep the Ubuntu packaging argv identical to the diagnostic route.
          'UNBOUND_LINUX_APPIMAGE_ONLY': fedora == null ? '0' : '1',
        },
      );
      Directory(libraries).deleteSync(recursive: true);
      if (release) {
        await run('cp', ['-a', symbols.path, '${pending.path}/symbols']);
        await run('cp', [
          '-a',
          '${fedora!.path}/symbols',
          '${pending.path}/symbols-fedora',
        ]);
        await run('cp', [
          '-a',
          '${fedora.path}/provenance',
          '${pending.path}/fedora-provenance',
        ]);
      }
      await run('cp', [
        '${bundle.path}/data/browser/runtime-versions.json',
        pending.path,
      ]);
      pending.renameSync(destination.path);
    } finally {
      if (pending.existsSync()) pending.deleteSync(recursive: true);
    }
    stdout.writeln('Linux $mode artifact archived at ${destination.path}');
    failing = false;
  } on ReleaseInputFailure catch (error) {
    failing = false;
    stderr.writeln('ERROR: ${error.message}');
    exitCode = 1;
  } finally {
    // Keep the private cache with build outputs: generated plugin paths and
    // package_config still reference it. The next locked preparation prunes it.
    if (stage.existsSync()) stage.deleteSync(recursive: true);
    if (fedora != null) {
      try {
        await removeFedoraWorkspace(
          fedora,
          podman: podman,
          run: (command, args) => run(command, args),
        );
      } on Object {
        // The outcome line already records this failure. While the build's
        // own failure is propagating, keep that one: it is the root cause.
        if (!failing) rethrow;
      }
    }
  }
}
