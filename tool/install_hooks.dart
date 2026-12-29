// SPDX-License-Identifier: MIT
import 'dart:io';

const expectedHooksPath = 'scripts/hooks';

Future<void> main(List<String> arguments) async {
  if (arguments.length > 1 ||
      (arguments.length == 1 && arguments.single != '--check')) {
    stderr.writeln('Usage: dart run tool/install_hooks.dart [--check]');
    exitCode = 64;
    return;
  }

  try {
    final repoRoot = await _findRepoRoot();
    final hook = File('$repoRoot/$expectedHooksPath/pre-commit');
    if (!await hook.exists()) {
      throw StateError('Missing hook source: $expectedHooksPath/pre-commit');
    }

    if (arguments.isNotEmpty) {
      await _checkInstallation(repoRoot);
      stdout.writeln(
        'Git hook installation is valid: core.hooksPath=$expectedHooksPath',
      );
      return;
    }

    await _runGit(<String>[
      'config',
      'core.hooksPath',
      expectedHooksPath,
    ], repoRoot: repoRoot);
    stdout.writeln(
      'Configured core.hooksPath=$expectedHooksPath for $repoRoot.',
    );

    if (!Platform.isWindows) {
      final chmod = await Process.run('chmod', <String>['u+x', hook.path]);
      if (chmod.exitCode != 0) {
        throw StateError(
          'Could not make $expectedHooksPath/pre-commit executable: '
          '${_processError(chmod)}',
        );
      }
      stdout.writeln('Made $expectedHooksPath/pre-commit executable.');
    }
  } on Object catch (error) {
    stderr.writeln('Hook installation failed: $error');
    exitCode = 1;
  }
}

String? validateHooksPath(
  String? configuredPath, {
  required bool directoryExists,
}) {
  if (configuredPath == null || configuredPath.trim().isEmpty) {
    return 'core.hooksPath is unset';
  }
  if (isAbsoluteHooksPath(configuredPath)) {
    return 'core.hooksPath must be relative, but is "$configuredPath"';
  }
  if (configuredPath != expectedHooksPath) {
    return 'core.hooksPath must be "$expectedHooksPath", '
        'but is "$configuredPath"';
  }
  if (!directoryExists) {
    return 'core.hooksPath points to missing directory "$configuredPath"';
  }
  return null;
}

bool isAbsoluteHooksPath(String path) {
  return path.startsWith('/') ||
      path.startsWith(r'\\') ||
      RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path);
}

Future<String> _findRepoRoot() async {
  final result = await Process.run('git', <String>[
    'rev-parse',
    '--show-toplevel',
  ]);
  if (result.exitCode != 0) {
    throw StateError('Not inside a Git worktree: ${_processError(result)}');
  }
  final root = (result.stdout as String).trim();
  if (root.isEmpty) {
    throw StateError('Git returned an empty worktree root');
  }
  return root;
}

Future<void> _checkInstallation(String repoRoot) async {
  final result = await Process.run('git', <String>[
    'config',
    '--get',
    'core.hooksPath',
  ], workingDirectory: repoRoot);
  if (result.exitCode != 0 && result.exitCode != 1) {
    throw StateError('Could not read core.hooksPath: ${_processError(result)}');
  }

  final configuredPath = result.exitCode == 0
      ? (result.stdout as String).trim()
      : null;
  final directoryExists =
      configuredPath != null &&
      Directory('$repoRoot/$configuredPath').existsSync();
  final validationError = validateHooksPath(
    configuredPath,
    directoryExists: directoryExists,
  );
  if (validationError != null) {
    throw StateError(
      '$validationError. Run dart run tool/install_hooks.dart to repair it.',
    );
  }
}

Future<void> _runGit(List<String> arguments, {required String repoRoot}) async {
  final result = await Process.run(
    'git',
    arguments,
    workingDirectory: repoRoot,
  );
  if (result.exitCode != 0) {
    throw StateError(
      'git ${arguments.join(' ')} failed: ${_processError(result)}',
    );
  }
}

String _processError(ProcessResult result) {
  final stderrText = (result.stderr as String).trim();
  if (stderrText.isNotEmpty) return stderrText;
  final stdoutText = (result.stdout as String).trim();
  if (stdoutText.isNotEmpty) return stdoutText;
  return 'exit ${result.exitCode}';
}
