// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _toolPath = '/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin';
const _gitError = '12:03AM ERR [git] fatal: fixture diff failed';

void main() {
  late Directory fixture;
  late Directory repo;
  late Directory bin;
  late File gitleaks;
  late Map<String, String> environment;

  Future<ProcessResult> run(String executable, List<String> arguments) =>
      Process.run(
        executable,
        arguments,
        workingDirectory: repo.path,
        environment: environment,
        includeParentEnvironment: false,
      );

  Future<void> checkedRun(String executable, List<String> arguments) async {
    final result = await run(executable, arguments);
    expect(
      result.exitCode,
      0,
      reason: '$executable $arguments: ${result.stderr}',
    );
  }

  Future<void> commit(List<String> arguments) => checkedRun('git', [
    '-c',
    'user.name=Fixture',
    '-c',
    'user.email=fixture@example.invalid',
    'commit',
    ...arguments,
  ]);

  Future<ProcessResult> scan(List<String> scope, String scanner) async {
    await gitleaks.writeAsString('#!/usr/bin/env bash\n$scanner\n');
    await checkedRun('chmod', ['+x', gitleaks.path]);
    return run('bash', ['scripts/check_secrets.sh', ...scope]);
  }

  group(
    'secret scan',
    () {
      setUp(() async {
        fixture = await Directory.systemTemp.createTemp('check-secrets-test-');
        addTearDown(() => fixture.delete(recursive: true));
        repo = await Directory(p.join(fixture.path, 'repo')).create();
        bin = await Directory(p.join(fixture.path, 'bin')).create();
        final home = await Directory(p.join(fixture.path, 'home')).create();
        gitleaks = File(p.join(bin.path, 'gitleaks'));
        environment = {
          'PATH': '${bin.path}:$_toolPath',
          'HOME': home.path,
          'TMPDIR': fixture.path,
          'GIT_CONFIG_NOSYSTEM': '1',
          'GITLEAKS_BIN': gitleaks.path,
        };

        await checkedRun('git', ['init', '-q', '--template=']);
        await commit(['--allow-empty', '-qm', 'fixture base']);
        await File(
          p.join(repo.path, 'sample.txt'),
        ).writeAsString('safe fixture\n');
        await checkedRun('git', ['add', '--', 'sample.txt']);

        final scripts = await Directory(p.join(repo.path, 'scripts')).create();
        await File(
          'scripts/check_secrets.sh',
        ).copy(p.join(scripts.path, 'check_secrets.sh'));
      });

      for (final scope in [
        ['--staged'],
        ['--worktree'],
        ['--range', 'HEAD..HEAD'],
        ['--full-history'],
      ]) {
        test('rejects a failed Git path list in ${scope.first}', () async {
          final git = File(p.join(bin.path, 'git'));
          await git.writeAsString('''#!/usr/bin/env bash
if [[ "\$1" == diff || ( "\$1" == rev-list && "\$2" == --objects ) ]]; then
  exit 1
fi
PATH="$_toolPath" exec git "\$@"
''');
          await checkedRun('chmod', ['+x', git.path]);

          final result = await scan(scope, 'exit 0');

          expect(result.exitCode, isNonZero);
          expect(result.stdout, isNot(contains('Secret scan passed')));
          expect(result.stderr, contains('Secret scan could not list'));
        });
      }

      test('passes HEAD and tags to the full-history scanner', () async {
        await checkedRun('git', ['switch', '-qc', 'fixture-side']);
        await commit(['-qm', 'side branch change']);
        await checkedRun('git', ['switch', '-q', '-']);

        final result = await scan(
          ['--full-history'],
          r"""printf '%s\n' "$@" """,
        );

        expect(result.exitCode, 0, reason: result.stderr.toString());
        expect(
          (result.stdout as String)
              .split('\n')
              .where((line) => line.startsWith('--log-opts=')),
          ['--log-opts=HEAD --tags'],
        );
        expect(result.stdout, contains('Secret scan passed ('));
      });

      test('checks forbidden paths in HEAD ancestry and tags', () async {
        const forbiddenPath = 'fixture.p12';
        await checkedRun('git', ['switch', '-qc', 'fixture-side']);
        await File(
          p.join(repo.path, forbiddenPath),
        ).writeAsString('plain text fixture\n');
        await checkedRun('git', ['add', '--', forbiddenPath]);
        await commit(['-qm', 'add forbidden path']);
        await checkedRun('git', ['switch', '-q', '-']);

        final branchOnly = await scan(['--full-history'], 'exit 0');
        expect(branchOnly.exitCode, 0, reason: branchOnly.stderr.toString());
        expect(branchOnly.stderr, isEmpty);

        await checkedRun('git', ['tag', 'fixture-tag', 'fixture-side']);
        final tagged = await scan(['--full-history'], 'exit 0');
        expect(tagged.exitCode, 1);
        expect(
          tagged.stderr,
          contains('Secret scan rejected forbidden credential paths'),
        );
        expect(tagged.stderr, contains(forbiddenPath));

        await checkedRun('git', ['tag', '-d', 'fixture-tag']);
        await checkedRun('git', ['merge', '--ff-only', 'fixture-side']);
        await checkedRun('git', ['rm', '--', forbiddenPath]);
        await commit(['-qm', 'remove forbidden path']);
        final ancestor = await scan(['--full-history'], 'exit 0');
        expect(ancestor.exitCode, 1);
        expect(
          ancestor.stderr,
          contains('Secret scan rejected forbidden credential paths'),
        );
        expect(ancestor.stderr, contains(forbiddenPath));
      });

      test('rejects a Git error reported by a successful scanner', () async {
        final result = await scan([
          '--staged',
        ], "printf '%s\\n' '$_gitError' >&2");

        expect(result.exitCode, isNonZero);
        expect(result.stdout, isNot(contains('Secret scan passed')));
        expect(result.stderr, contains('$_gitError\n'));
      });

      test('passes a clean staged file', () async {
        final result = await scan(['--staged'], 'exit 0');

        expect(result.exitCode, 0);
        expect(result.stdout, contains('Secret scan passed'));
        expect(result.stderr, isEmpty);
      });

      test('preserves the scanner findings exit code and output', () async {
        final result = await scan(
          ['--staged'],
          r'''
printf 'redacted finding\n'
printf 'WRN leaks found: 1\n' >&2
exit 7
''',
        );

        expect(result.exitCode, 7);
        expect(result.stdout, 'redacted finding\n');
        expect(result.stderr, 'WRN leaks found: 1\n');
      });
    },
    skip: Platform.isWindows ? 'The secret scan fixture requires Bash.' : false,
  );
}
