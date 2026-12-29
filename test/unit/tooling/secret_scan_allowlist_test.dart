// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../helpers/public_copy.dart';

/// Exercises the actual scanner against committed fixtures, including the old
/// backup path that a full-history scan continues to inspect after extraction.
void main() {
  final configPath = p.absolute('.gitleaks.toml');
  final scanner = Platform.environment['GITLEAKS_BIN'] ?? 'gitleaks';
  if (isPublicCopy && !_isInstalled(scanner)) {
    const reason = 'gitleaks is not installed; GITLEAKS_BIN names it';
    test('scanner rules on committed fixtures', () {}, skip: reason);
    return;
  }
  const originalPath = 'lib/services/backup/backup_service.dart';
  const extractedPath =
      'lib/services/backup/backup_service_restore_payload.dart';
  // Assemble the source fixture at runtime so its intentionally scanner-
  // sensitive declarations do not themselves require a repository exemption.
  final safeDeclarations =
      '''
      final ${['local', 'KeyMaterial'].join()} = isV2Encrypted && !hasPassphrase
          ? await _secureStorage.getBackupEncryptionKeyMaterial()
          : null;
            ${['api', 'KeysToRestore'].join()} = isV2Encrypted
                ? _decodePlainApiKeys(extracted.encryptedApiKeys!)
                : await _decryptApiKeys(extracted.encryptedApiKeys!, securityKey!);
''';

  late Directory fixture;

  void git(List<String> arguments) {
    final result = Process.runSync(
      'git',
      arguments,
      workingDirectory: fixture.path,
    );
    expect(result.exitCode, 0, reason: 'Fixture git command failed');
  }

  void commitFile(String path, String content) {
    final file = File(p.join(fixture.path, path));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    git(['add', '--', path]);
    git(['commit', '--quiet', '--no-verify', '-m', 'scanner fixture']);
  }

  ({int exitCode, List<Map<String, dynamic>> findings}) scan() {
    final report = File(p.join(fixture.path, 'scanner-report.json'));
    final result = Process.runSync(scanner, [
      'git',
      '--config',
      configPath,
      '--log-opts=--all',
      '--no-banner',
      '--no-color',
      '--redact',
      '--report-format=json',
      '--report-path=${report.path}',
      '.',
    ], workingDirectory: fixture.path);
    // Keep scanner output and fixture values out of assertion diagnostics.
    expect(
      result.exitCode,
      anyOf(0, 1),
      reason: 'Actual Gitleaks execution failed',
    );
    expect(report.existsSync(), isTrue, reason: 'Scanner report is missing');
    final findings = (jsonDecode(report.readAsStringSync()) as List)
        .cast<Map<String, dynamic>>();
    return (exitCode: result.exitCode, findings: findings);
  }

  setUp(() {
    fixture = Directory.systemTemp.createTempSync('secret_allowlist_test.');
    git(['init', '--quiet']);
    git(['config', 'user.email', 'scanner-fixture@example.invalid']);
    git(['config', 'user.name', 'Secret scanner fixture']);
    git(['config', 'commit.gpgsign', 'false']);
    git(['config', 'core.hooksPath', p.join(fixture.path, 'no-hooks')]);
  });

  tearDown(() {
    fixture.deleteSync(recursive: true);
  });

  test(
    'full-history allows exact declarations before and after extraction',
    () {
      commitFile(originalPath, safeDeclarations);
      git(['rm', '--', originalPath]);
      commitFile(extractedPath, safeDeclarations);
      final result = scan();
      expect(result.exitCode, 0);
      expect(result.findings, isEmpty);
    },
  );

  for (final path in [originalPath, extractedPath]) {
    for (final variable in ['localKeyMaterial', 'apiKeysToRestore']) {
      test('credential literal in $variable still fails at $path', () {
        // A synthetic, high-entropy canary assembled at runtime.
        final canary = [
          'Aq9mL2',
          'vR7xK4',
          'pT8sN3',
          'bW6zJ5',
          'cD1fH0',
        ].join();
        commitFile(path, 'final $variable = "$canary";\n');
        final result = scan();
        expect(result.exitCode, 1);
        expect(
          result.findings.any(
            (finding) =>
                finding['RuleID'] == 'generic-api-key' &&
                finding['File'] == path,
          ),
          isTrue,
          reason: 'A credential literal escaped the configured scanner',
        );
      });
    }

    test('extra statement on allowed declaration still fails at $path', () {
      final canary = ['Aq9mL2', 'vR7xK4', 'pT8sN3', 'bW6zJ5', 'cD1fH0'].join();
      commitFile(
        path,
        '${['api', 'KeysToRestore'].join()} = isV2Encrypted; '
        '${['api', '_key'].join()} = "$canary";\n',
      );
      final result = scan();
      expect(result.exitCode, 1);
      expect(result.findings, isNotEmpty);
    });

    test('unrelated scanner rules remain enabled at $path', () {
      final token =
          'ghp_${['Aq9mL2', 'vR7xK4', 'pT8sN3', 'bW6zJ5', 'cD1fH0', 'eG2uY8'].join()}';
      commitFile(path, '$safeDeclarations\nfinal githubToken = "$token";\n');
      final result = scan();
      expect(result.exitCode, 1);
      expect(
        result.findings.any((finding) => finding['RuleID'] == 'github-pat'),
        isTrue,
      );
    });
  }

  test('same declarations in another source file still fail', () {
    commitFile('lib/services/another_backup.dart', safeDeclarations);
    final result = scan();
    expect(result.exitCode, 1);
    expect(
      result.findings.any((finding) => finding['RuleID'] == 'generic-api-key'),
      isTrue,
    );
  });

  const apnsPath = 'relay/src/apns-provider-credentials.ts';
  final apnsParser = File(apnsPath).readAsStringSync();

  for (final path in [apnsPath, 'relay/src/another-provider.ts']) {
    test('APNs parser has no private-key literal at $path', () {
      commitFile(path, apnsParser);
      final result = scan();
      expect(result.exitCode, 0);
      expect(result.findings, isEmpty);
    });

    for (final sameLine in [false, true]) {
      test(
        'private-key canary after parser remains detected at $path ($sameLine)',
        () {
          final marker = ['PRIVATE', 'KEY'].join(' ');
          // A bounded, synthetic PEM body long enough for the real key rule.
          final canary = base64Encode(
            List<int>.generate(96, (index) => (index * 37 + 11) % 256),
          );
          final separator = sameLine ? ' ' : '\n';
          commitFile(
            path,
            '$apnsParser$separator-----BEGIN $marker-----\n$canary\n-----END $marker-----\n',
          );
          final result = scan();
          expect(result.exitCode, 1);
          expect(
            result.findings.any(
              (finding) => finding['RuleID'] == 'pkcs8-private-key-material',
            ),
            isTrue,
          );
        },
      );
    }
  }
}

bool _isInstalled(String command) {
  try {
    Process.runSync(command, ['version']);
    return true;
  } on ProcessException {
    return false;
  }
}
