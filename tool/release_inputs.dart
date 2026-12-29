// SPDX-License-Identifier: MIT
/// Repository trust checks shared by Linux and Android release builds.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/core/utils/sensitive_data_redactor.dart';

/// A release refusal whose message includes an operator remedy.
final class ReleaseInputFailure implements Exception {
  const ReleaseInputFailure(this.message);

  /// Cause and corrective action, safe to print at the build boundary.
  final String message;

  @override
  String toString() => message;
}

/// Injectable process boundary; tests never download or compile.
typedef ReleaseInputProcessRunner =
    Future<ProcessResult> Function(
      String executable,
      List<String> arguments, {
      required String workingDirectory,
      required Map<String, String> environment,
    });

Future<ProcessResult> _run(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  required Map<String, String> environment,
}) => Process.run(
  executable,
  arguments,
  workingDirectory: workingDirectory,
  // Git must not inherit redirection/configuration variables from the driver.
  includeParentEnvironment: executable != 'git',
  environment: executable == 'git'
      ? {
          for (final entry in Platform.environment.entries)
            if (const {
              'PATH',
              'HOME',
              'SYSTEMROOT',
              'WINDIR',
              'USERPROFILE',
              'HOMEDRIVE',
              'HOMEPATH',
              'TEMP',
              'TMP',
              'PATHEXT',
              'LANG',
              'LC_ALL',
              'LC_CTYPE',
            }.contains(entry.key.toUpperCase()))
              entry.key: entry.value,
          for (final entry in environment.entries)
            if (!entry.key.toUpperCase().startsWith('GIT_'))
              entry.key: entry.value,
        }
      : environment,
  runInShell: Platform.isWindows && executable.endsWith('.bat'),
);

final _releaseInputsKey = Object();
// Keep Windows handles reachable until process exit as well as Unix descriptors.
final _retainedInputs = <ReleaseInputs>{};

/// File boundaries for deterministic failure tests without real dependency tools.
class ReleaseInputFiles {
  const ReleaseInputFiles();

  /// Process filesystem to inspect on Linux; tests can supply a bounded view.
  @visibleForTesting
  String get procRoot => '/proc';

  /// Real uid of the scanning process, independent of environment variables.
  @visibleForTesting
  int get currentUserId => DynamicLibrary.process()
      .lookupFunction<Uint32 Function(), int Function()>('getuid')();

  /// Owner of the process directory, from Linux statx (never proc status text).
  /// Throws on unknown ownership; ENOENT alone proves directory disappearance.
  @visibleForTesting
  int processOwnerUid(String path) {
    final library = DynamicLibrary.process();
    final statx = library
        .lookupFunction<
          Int Function(Int, Pointer<Utf8>, Int, Uint32, Pointer<Uint8>),
          int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>)
        >('statx');
    final encoded = path.toNativeUtf8();
    // Linux statx has a fixed 256-byte ABI on all architectures. stx_mask is
    // at byte 0 and stx_uid at byte 20; STATX_UID is 0x8. Follow proc-view links.
    final buffer = calloc<Uint8>(256);
    try {
      if (statx(-100, encoded, 0, 0x8, buffer) != 0) {
        final errno = library
            .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
              '__errno_location',
            )()
            .value;
        throw FileSystemException(
          'Process directory stat failed',
          path,
          OSError('statx failed', errno),
        );
      }
      final fields = buffer.cast<Uint32>();
      if (fields[0] & 0x8 == 0) {
        throw FileSystemException('Process directory owner unavailable', path);
      }
      return fields[5];
    } finally {
      calloc.free(buffer);
      calloc.free(encoded);
    }
  }

  /// Folder birth time only: absence of STATX_BTIME never falls back to mtime.
  @visibleForTesting
  int? cacheBirthTimeNanoseconds(String path) {
    final statx = DynamicLibrary.process()
        .lookupFunction<
          Int Function(Int, Pointer<Utf8>, Int, Uint32, Pointer<Uint8>),
          int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>)
        >('statx');
    final encoded = path.toNativeUtf8();
    final buffer = calloc<Uint8>(256);
    try {
      if (statx(-100, encoded, 0, 0x800, buffer) != 0 ||
          buffer.cast<Uint32>()[0] & 0x800 == 0) {
        return null;
      }
      // Fixed Linux statx ABI: stx_btime at byte 80 (seconds, nanoseconds).
      final seconds = (buffer + 80).cast<Int64>().value;
      final nanos = (buffer + 88).cast<Uint32>().value;
      if (seconds < 0 || nanos >= 1000000000) return null;
      final birth =
          BigInt.from(seconds) * BigInt.from(1000000000) + BigInt.from(nanos);
      return birth.isValidInt ? birth.toInt() : null;
    } finally {
      calloc.free(buffer);
      calloc.free(encoded);
    }
  }

  /// Linux sysconf selector _SC_CLK_TCK is 2; nonpositive results are unknown.
  @visibleForTesting
  int get clockTicksPerSecond => DynamicLibrary.process()
      .lookupFunction<Long Function(Int), int Function(int)>('sysconf')(2);

  /// Link boundary for deterministic descriptor-disappearance races.
  @visibleForTesting
  String processLinkTarget(String path) => Link(path).targetSync();

  /// Snapshot before pub can change the selected configuration.
  List<int>? snapshot(File file) =>
      file.existsSync() ? file.readAsBytesSync() : null;

  /// Restore one saved file, including its previous absence.
  void restore(File file, List<int>? bytes) {
    if (bytes != null) {
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(bytes);
    } else if (file.existsSync()) {
      file.deleteSync();
    }
  }

  /// Delete a direct cache entry; deleting a link never follows its target.
  void remove(FileSystemEntity entry) => entry.deleteSync(recursive: true);

  /// CLI diagnostics owner for nonfatal cleanup failures.
  void report(String message) =>
      stderr.writeln(message.replaceAll(RegExp(r'[\r\n]+'), ' '));
}

/// Inputs selected by Android compiler commands in this build only.
ReleaseInputs? get currentReleaseInputs =>
    Zone.current[_releaseInputsKey] as ReleaseInputs?;

/// Build-private dependency cache. The SDK check excludes ignored bin/cache;
/// verification of those engine/tool artifacts belongs to wave 2.
final class ReleaseInputs {
  ReleaseInputs({required this.cache, required this.sdk});

  /// Newly created cache, never a caller-provided warm cache.
  final Directory cache;

  /// SDK that runs the build tool, verified against the repository pin.
  final String sdk;

  OwnedFileLock? _checkoutLock;

  /// Absolute cache path mounted into Linux containers.
  String get pubCache => cache.path;

  /// Environment merged into all release compiler commands.
  Map<String, String> get environment => {'PUB_CACHE': pubCache};

  /// Launcher from the verified SDK, independent of PATH.
  String get flutterExecutable =>
      p.join(sdk, 'bin', Platform.isWindows ? 'flutter.bat' : 'flutter');

  /// Carry the verified inputs across asynchronous Android build steps.
  Future<T> run<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_releaseInputsKey: this});

  /// Test-only process-exit simulation; retain the selected cache/configuration.
  /// Production callers must hold checkout ownership until their process exits.
  @visibleForTesting
  Future<void> releaseCheckoutForTesting() async {
    _retainedInputs.remove(this);
    await _checkoutLock?.close();
  }

  /// Remove a rejected cache, or a test cache whose configuration is discarded.
  /// Successful builds retain it because generated plugin paths reference it.
  Future<void> dispose() async {
    try {
      if (cache.existsSync()) cache.deleteSync(recursive: true);
    } finally {
      _retainedInputs.remove(this);
      await _checkoutLock?.close();
    }
  }
}

/// Locate the SDK from the running Dart executable, never from PATH.
String runningFlutterSdk() {
  var directory = File(Platform.resolvedExecutable).parent;
  while (!File(p.join(directory.path, 'bin', 'flutter')).existsSync() &&
      !File(p.join(directory.path, 'bin', 'flutter.bat')).existsSync()) {
    if (directory.parent.path == directory.path) {
      throw const ReleaseInputFailure(
        'Cannot locate the running Flutter SDK. Run this tool with '
        '<pinned-flutter-sdk>/bin/dart.',
      );
    }
    directory = directory.parent;
  }
  return directory.path;
}

/// Verify tracked SDK sources, fetch lockfile-verified archives into an empty
/// cache, and reject package configuration that still selects shared packages.
Future<ReleaseInputs> prepareReleaseInputs({
  required String projectRoot,
  required Directory stage,
  String? sdk,
  ReleaseInputProcessRunner processRunner = _run,
  ReleaseInputFiles files = const ReleaseInputFiles(),
}) async {
  try {
    return await _prepareReleaseInputs(
      projectRoot: projectRoot,
      stage: stage,
      sdk: sdk,
      processRunner: processRunner,
      files: files,
    );
  } on ReleaseInputFailure {
    rethrow;
  } catch (error) {
    throw ReleaseInputFailure(
      'Cannot verify release inputs: $error. Restore '
      'tool/release_toolchain_pins.json and .flutter-version from the reviewed '
      'repository; make git available on PATH, check that the pinned Flutter SDK '
      'is readable and ${stage.path} is writable, then retry.',
    );
  }
}

Future<ReleaseInputs> _prepareReleaseInputs({
  required String projectRoot,
  required Directory stage,
  required String? sdk,
  required ReleaseInputProcessRunner processRunner,
  required ReleaseInputFiles files,
}) async {
  final sdkRoot = await _verifyReleaseSdk(projectRoot, sdk, processRunner);
  stage = Directory(_verifyStage(projectRoot, stage));
  // These are the only writes allowed before acquiring checkout ownership.
  stage.createSync(recursive: true);
  final lockPath = p.join(stage.resolveSymbolicLinksSync(), '.release.lock');
  final lock = await OwnedFileLock.tryAcquire(File(lockPath));
  if (lock == null) {
    throw ReleaseInputFailure(
      'release_checkout_busy: another release owns $lockPath. '
      'Wait for that process to exit before retrying.',
    );
  }
  ReleaseInputs? inputs;
  final previousConfig = <String, List<int>?>{};
  var snapshotsComplete = false;
  try {
    inputs = ReleaseInputs(
      cache: stage.createTempSync('release-pub-cache-'),
      sdk: sdkRoot,
    ).._checkoutLock = lock;
    for (final name in [
      '.dart_tool/package_config.json',
      '.dart_tool/package_graph.json',
      '.flutter-plugins-dependencies',
    ]) {
      previousConfig[name] = files.snapshot(File(p.join(projectRoot, name)));
    }
    snapshotsComplete = true;
    final pub = await processRunner(
      inputs.flutterExecutable,
      ['pub', 'get', '--enforce-lockfile'],
      workingDirectory: projectRoot,
      environment: inputs.environment,
    );
    if (pub.exitCode != 0) {
      throw ReleaseInputFailure(
        'Release flutter pub get --enforce-lockfile failed (exit ${pub.exitCode}). '
        'Check network access and pubspec.lock archive hashes, then retry with '
        'a new empty release cache.\n${SensitiveDataRedactor.redact(pub.stdout.toString())}\n${SensitiveDataRedactor.redact(pub.stderr.toString())}',
      );
    }
    verifyReleasePackageConfig(projectRoot: projectRoot, inputs: inputs);
    _pruneReleaseCaches(stage, inputs.cache, files);
    _retainedInputs.add(inputs);
    return inputs;
  } catch (error, stack) {
    // A snapshot failure precedes all pub mutations, so needs no restoration.
    if (snapshotsComplete) {
      for (final entry in previousConfig.entries) {
        try {
          files.restore(File(p.join(projectRoot, entry.key)), entry.value);
        } catch (restoreError) {
          files.report(
            'release_restore_failed: ${p.join(projectRoot, entry.key)}: $restoreError',
          );
        }
      }
    }
    try {
      if (inputs != null) {
        await inputs.dispose();
      } else {
        await lock.close();
      }
    } catch (disposeError) {
      files.report(
        'release_cache_dispose_failed: ${inputs?.pubCache}: $disposeError',
      );
    }
    // The preparation boundary reports the original failure, even if cleanup fails.
    Error.throwWithStackTrace(error, stack);
  }
}

Future<String> _verifyReleaseSdk(
  String projectRoot,
  String? sdk,
  ReleaseInputProcessRunner processRunner,
) async {
  final sdkRoot = sdk ?? runningFlutterSdk();
  final pinFile = File(p.join(projectRoot, 'tool/release_toolchain_pins.json'));
  final pins = jsonDecode(pinFile.readAsStringSync()) as Map;
  final version = File(
    p.join(projectRoot, '.flutter-version'),
  ).readAsStringSync().trim();
  final revision = pins['framework_revision'];
  if (pins['flutter_version'] != version ||
      revision is! String ||
      !RegExp(r'^[0-9a-f]{40}$').hasMatch(revision)) {
    throw const ReleaseInputFailure(
      'Flutter repository pins disagree or are invalid. Restore .flutter-version '
      'and tool/release_toolchain_pins.json to the same reviewed upstream tag.',
    );
  }
  final head = await processRunner(
    'git',
    ['--no-optional-locks', '-C', sdkRoot, 'rev-parse', 'HEAD'],
    workingDirectory: projectRoot,
    environment: const {},
  );
  if (head.exitCode != 0 || head.stdout.toString().trim() != revision) {
    throw ReleaseInputFailure(
      'Flutter SDK revision mismatch at $sdkRoot: expected $revision, '
      'found ${head.stdout.toString().trim()}. '
      'Run git clone --branch $version https://github.com/flutter/flutter '
      '<new-sdk>, then invoke <new-sdk>/bin/dart.',
    );
  }
  final status = await processRunner(
    'git',
    [
      '--no-optional-locks',
      '-C',
      sdkRoot,
      'status',
      '--porcelain',
      '--untracked-files=all',
    ],
    workingDirectory: projectRoot,
    environment: const {},
  );
  if (status.exitCode != 0 || status.stdout.toString().trim().isNotEmpty) {
    throw ReleaseInputFailure(
      'Flutter SDK is dirty or unreadable at $sdkRoot:\n${status.stdout}'
      'Review git --no-optional-locks -C "$sdkRoot" status --porcelain '
      '--untracked-files=all; preserve local work, then run git -C "$sdkRoot" '
      'restore --source=$revision --staged --worktree . and remove the reported '
      'untracked files before retrying.',
    );
  }
  return sdkRoot;
}

String _verifyStage(String projectRoot, Directory stage) {
  final root = Directory(projectRoot).resolveSymbolicLinksSync();
  var ancestor = stage.absolute;
  final missing = <String>[];
  while (FileSystemEntity.typeSync(ancestor.path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    missing.insert(0, p.basename(ancestor.path));
    if (ancestor.parent.path == ancestor.path) break;
    ancestor = ancestor.parent;
  }
  final resolved = p.normalize(
    p.joinAll([ancestor.resolveSymbolicLinksSync(), ...missing]),
  );
  if (!p.isWithin(root, resolved) ||
      !p.equals(resolved, p.join(root, 'build/release-inputs'))) {
    throw ReleaseInputFailure(
      'release_stage_outside_project: ${stage.path} resolves to $resolved; '
      'use the checkout build/release-inputs directory.',
    );
  }
  return resolved;
}

void _pruneReleaseCaches(
  Directory stage,
  Directory selected,
  ReleaseInputFiles files,
) {
  // A killed driver can leave a compiler using its cache after lock release.
  // Failed inspection retains rather than risking that consumer's inputs.
  try {
    for (final entry in stage.listSync(followLinks: false)) {
      if (!p.basename(entry.path).startsWith('release-pub-cache-') ||
          p.equals(entry.path, selected.path)) {
        continue;
      }
      try {
        final reason = entry is Directory && Platform.isLinux
            ? _linuxCacheUseReason(entry, files)
            : null;
        if (reason != null) {
          files.report('release_cache_kept: ${entry.path}: $reason');
          continue;
        }
        files.remove(entry);
      } catch (error) {
        files.report('release_cache_prune_failed: ${entry.path}: $error');
      }
    }
  } catch (error) {
    files.report('release_cache_prune_failed: ${stage.path}: $error');
  }
}

// Clock sources:
// /proc/<pid>/stat field 22 / sysconf(_SC_CLK_TCK), btime in /proc/stat,
// and folder statx STATX_BTIME (validated in the returned mask). No mtime fallback.
// Compare integer nanoseconds, rounding start upward to preserve the 60 s margin.
bool _predatesCache(String process, Directory cache, ReleaseInputFiles files) {
  final birth = files.cacheBirthTimeNanoseconds(cache.path);
  final rate = files.clockTicksPerSecond;
  if (birth == null || rate <= 0) return false;
  final stat = File('$process/stat').readAsStringSync();
  final close = stat.lastIndexOf(')');
  if (close < 0 || !RegExp(r'^\d+ \(').hasMatch(stat)) return false;
  final fields = stat.substring(close + 1).trim().split(RegExp(r'\s+'));
  if (fields.length <= 19 || !RegExp(r'^\d+$').hasMatch(fields[19])) {
    return false;
  }
  final ticks = BigInt.tryParse(fields[19]);
  final boot = RegExp(
    r'^btime (\d+)$',
    multiLine: true,
  ).firstMatch(File('${files.procRoot}/stat').readAsStringSync());
  final seconds = boot == null ? null : BigInt.tryParse(boot.group(1)!);
  if (ticks == null || seconds == null) return false;
  final nanos = BigInt.from(1000000000);
  final tickRate = BigInt.from(rate);
  final start =
      seconds * nanos + (ticks * nanos + tickRate - BigInt.one) ~/ tickRate;
  return BigInt.from(birth) - start >= BigInt.from(60) * nanos;
}

// Null means no observed use or unresolved inspection failure.
String? _linuxCacheUseReason(Directory cache, ReleaseInputFiles files) {
  try {
    final root = cache.resolveSymbolicLinksSync();
    bool inside(String path) {
      // Linux appends this suffix to paths for unlinked but still open files.
      final clean = path.replaceFirst(RegExp(r' \(deleted\)$'), '');
      return p.equals(root, clean) || p.isWithin(root, clean);
    }

    for (final process in Directory(
      files.procRoot,
    ).listSync(followLinks: false)) {
      final id = p.basename(process.path);
      if (!RegExp(r'^[0-9]+$').hasMatch(id) || int.tryParse(id) == pid) {
        continue;
      }
      final prefix = process.path;
      var cwdReadable = false;
      var vanishedFd = false;
      try {
        final cwd = files.processLinkTarget('$prefix/cwd');
        cwdReadable = true;
        if (inside(cwd)) return 'in use by pid $id';
        for (final fd in Directory('$prefix/fd').listSync(followLinks: false)) {
          String target;
          try {
            target = files.processLinkTarget(fd.path);
          } on FileSystemException catch (error) {
            if (error.osError?.errorCode != 2) rethrow;
            vanishedFd = true;
            target = files.processLinkTarget(fd.path);
            vanishedFd = false;
          }
          if (inside(target)) return 'in use by pid $id';
        }
        for (final line in File('$prefix/maps').readAsLinesSync()) {
          // The first five columns precede the full pathname.
          final match = RegExp(
            r'^\S+\s+\S+\s+\S+\s+\S+\s+\S+(?:\s+(.*))?$',
          ).firstMatch(line);
          if (match == null) return 'in-use check failed';
          final path = match.group(1);
          if (path != null && inside(path.replaceAll(r'\012', '\n'))) {
            return 'in use by pid $id';
          }
        }
      } catch (_) {
        // Stat the directory after the failure: a missing cwd/fd/maps alone
        // does not prove exit. EACCES and other stat failures remain unknown.
        final int owner;
        try {
          owner = files.processOwnerUid(prefix);
        } on FileSystemException catch (error) {
          if (error.osError?.errorCode == 2) continue; // ENOENT
          final errno = switch (error.osError?.errorCode) {
            13 => 'EACCES',
            22 => 'EINVAL',
            null => 'errno unavailable',
            final code => 'errno $code',
          };
          return 'in-use check failed: owner unreadable ($errno)';
        }
        if (!cwdReadable && owner != files.currentUserId) continue;
        // A twice-unreadable vanished fd on a present process always keeps.
        if (vanishedFd) return 'in-use check failed';
        if (owner == files.currentUserId &&
            _predatesCache(prefix, cache, files)) {
          continue;
        }
        // Readable foreign cwd still requires complete fd/maps inspection.
        return 'in-use check failed';
      }
    }
    return null;
  } catch (_) {
    // The prune caller reports this conservative outcome with the cache path.
    return 'in-use check failed';
  }
}

/// Local path packages must stay in the checkout; SDK packages in the pinned
/// SDK. Every other package must resolve to the newly downloaded private cache.
void verifyReleasePackageConfig({
  required String projectRoot,
  required ReleaseInputs inputs,
}) {
  final file = File(p.join(projectRoot, '.dart_tool/package_config.json'));
  final config = jsonDecode(file.readAsStringSync()) as Map;
  var cachedPackages = 0;
  for (final package in config['packages'] as List) {
    final uri = file.uri.resolve(package['rootUri'] as String);
    final path = Directory.fromUri(uri).resolveSymbolicLinksSync();
    final cache = inputs.cache.resolveSymbolicLinksSync();
    if (p.isWithin(cache, path)) {
      cachedPackages++;
      continue;
    }
    if (p.equals(path, projectRoot) ||
        p.isWithin(p.join(projectRoot, 'packages'), path) ||
        p.isWithin(p.join(projectRoot, 'third_party'), path) ||
        p.isWithin(p.join(inputs.sdk, 'packages'), path) ||
        // SDK-generated engine packages are in ignored bin/cache (wave 2).
        (const ['sky_engine', 'flutter_gpu'].contains(package['name']) &&
            p.equals(
              p.join(inputs.sdk, 'bin/cache/pkg', package['name'] as String),
              path,
            ))) {
      continue;
    }
    throw ReleaseInputFailure(
      'Release package ${package['name']} resolves outside the private PUB_CACHE: '
      '$path. Remove .dart_tool/package_config.json and rerun this release tool '
      'to fetch lockfile-verified packages into a new empty cache.',
    );
  }
  if (cachedPackages == 0) {
    throw const ReleaseInputFailure(
      'Release package_config.json selects no private cached packages. '
      'Remove .dart_tool/package_config.json and rerun the release tool.',
    );
  }
}
