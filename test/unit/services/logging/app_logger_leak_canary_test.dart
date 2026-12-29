// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/sensitive_data_redactor.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

/// Negative half of the logging contract: no secret reaches any sink, from any
/// ingress.
///
/// This is the test that did not exist before commit `b38eb612`. Without it,
/// the only way anyone could be confident logs were safe was to persist
/// nothing at all — which is exactly what that commit did, and why logs became
/// undiagnosable. A cross-product canary matrix is what buys back the ability
/// to log detail *and* be sure it is clean.
///
/// Read together with `app_logger_diagnostics_test.dart`, which proves the
/// diagnostic detail is present. A change that makes this file pass by
/// deleting the payload will make that one fail.
void main() {
  /// Secret- and content-shaped inputs. Each must never survive to a sink.
  ///
  /// The opaque/vendor entries exist because the redactor is a denylist and
  /// denylists always trail reality — Mistral, Cohere and Groq issue bare
  /// high-entropy strings with no recognisable prefix.
  const canaries = <String, String>{
    'openai': 'sk-proj-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    'openaiShort': 'sk-abc1234567',
    'google': 'AIzaSyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    'jwt': 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.AAAAAAAAAAbbbb',
    'bearer': 'Bearer AAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    'opaqueVendor': 'Xk3mQp9vRt7wLs2nBd8hFj4cYe6uZa1gMi5oNw0pTr',
    'aws': 'AKIAIOSFODNN7EXAMPLE',
    'github': 'ghp_A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8',
    'slack': 'xoxb-1234567890-abcdefghijklmnop',
    'supabase': 'sbp_a1b2c3d4e5f6g7h8i9j0k1l2m3n4o5p6q7r8',
    'email': 'canary.user@example.com',
    'queryParam': 'https://api.example/x?access_token=CANARYTOKENVALUE1234',
  };

  /// Local storage redacts usernames; exports discard complete paths.
  const pathCanaries = <String, String>{
    'winPath': r'C:\Users\canaryuser\AppData\Roaming\x',
    'nixPath': '/home/canaryuser/project/x.dart',
    'macPath': '/Users/canaryuser/project/x.dart',
  };

  Future<AppLogger> loggerInTempDir(String label) async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-canary-$label-',
    );
    addTearDown(() async {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    return AppLogger.forTesting(logFile: file);
  }

  group('no canary survives any ingress into the durable file', () {
    canaries.forEach((name, secret) {
      test('$name is redacted from every free-text channel', () async {
        final logger = await loggerInTempDir(name);
        final sessionLines = <String>[];
        logger.installSessionSink(sessionLines.add);
        addTearDown(logger.clearSessionSink);

        // Ingress 1: the message.
        logger.info('config loaded value=$secret');
        // Ingress 2: the exception's toString().
        logger.error('request failed', StateError(secret));
        // Ingress 3: the stack trace text.
        logger.error(
          'handler blew up',
          Exception('boom'),
          StackTrace.fromString('#0 fn (package:x/y.dart:1:1) $secret'),
        );
        // Ingress 4: a warning's error channel.
        logger.warning('degraded', error: ArgumentError(secret));
        // Ingress 5: the bounded structured schemas.
        logger.event(
          LogEvents.recoveryLegacyGuestImportFailed,
          fields: recoveryCheckpointFields(
            operation: RecoveryDiagnosticOperation.legacyGuestImport,
            stage: secret,
            status: RecoveryDiagnosticStatus.failed,
            elapsed: const Duration(milliseconds: 1),
            errorCode: secret,
          ),
          releaseVisible: true,
        );
        logger.event(
          LogEvents.syncAttachmentSyncFailed,
          fields: syncCheckpointFields(
            stage: secret,
            status: SyncDiagnosticStatus.failed,
            elapsed: const Duration(milliseconds: 1),
            errorCode: secret,
          ),
          releaseVisible: true,
        );
        await logger.waitForPendingWrites();

        final onDisk = await File(
          (await logger.getLogFilePath())!,
        ).readAsString();
        final viewer = await logger.getLogContent();
        final support = await logger.getSupportLogContent();
        final session = sessionLines.join('\n');

        for (final MapEntry(key: sink, value: output) in {
          'durable file': onDisk,
          'in-app viewer': viewer,
          'metadata-only export': support,
          'session sink': session,
        }.entries) {
          expect(
            output,
            isNot(contains(secret)),
            reason: '$name leaked into the $sink',
          );
        }
      });
    });

    pathCanaries.forEach((name, path) {
      test('$name discloses no username', () async {
        final logger = await loggerInTempDir(name);

        logger.error('file op failed', FileSystemException('denied', path));
        logger.info('resolved path=$path');
        await logger.waitForPendingWrites();

        final onDisk = await File(
          (await logger.getLogFilePath())!,
        ).readAsString();
        expect(onDisk, isNot(contains('canaryuser')));
        expect(onDisk, contains('USER_REDACTED'));
        final exported = await logger.getLogContent();
        expect(exported, contains('[PATH_REDACTED]'));
        expect(exported, isNot(contains('project/x.dart')));
        expect(exported, isNot(contains('AppData')));
        expect(exported, isNot(contains('[USER_REDACTED]')));
      });
    });
  });

  group('redactor coverage', () {
    test('every canary is rewritten by the shared redactor', () {
      canaries.forEach((name, secret) {
        expect(
          SensitiveDataRedactor.redact('prefix $secret suffix'),
          isNot(contains(secret)),
          reason: '$name survived redact()',
        );
        expect(
          SensitiveDataRedactor.redactGeneric('prefix $secret suffix'),
          isNot(contains(secret)),
          reason: '$name survived redactGeneric()',
        );
      });
    });

    test('opaque high-entropy tokens are caught without a known prefix', () {
      // The class of key the denylist cannot enumerate: no vendor prefix, no
      // structure, just entropy. This is the backstop that makes it safe to
      // persist provider error bodies at all.
      const opaque = 'Zt4KpX9wQm2LrN7vBd5HsJc8YeU6aG1oMi3fNw0pTrAb';
      expect(SensitiveDataRedactor.redact(opaque), isNot(contains(opaque)));
    });

    test('redaction does not eat ordinary diagnostics', () {
      // Over-redaction is the other failure mode: a redactor that destroys
      // model ids, symbol names and counts is as useless as no logging.
      const benign =
          'model=anthropic/claude-opus-4-20250514 '
          'op=pull_conversations stage=apply_batch '
          'handler=_SyncPipelineAttachmentOrchestrator '
          'applied=31 failed=19 elapsedMs=8412 status=409';
      expect(SensitiveDataRedactor.redact(benign), benign);
    });

    test('redaction is idempotent', () {
      // The file is redacted on write and again on read; a second pass must
      // not corrupt or re-match the replacement tokens.
      for (final secret in canaries.values) {
        final once = SensitiveDataRedactor.redact('v=$secret');
        expect(SensitiveDataRedactor.redact(once), once);
      }
    });

    test('sensitive map keys are replaced wholesale', () {
      final redacted =
          SensitiveDataRedactor.redactValue({
                'apiKey': 'anything-at-all',
                'passphrase': 'correct horse battery staple',
                'sessionCookie': 'abc123',
                'appliedCount': 31,
              })
              as Map;

      expect(redacted['apiKey'], '[REDACTED]');
      expect(redacted['passphrase'], '[REDACTED]');
      expect(redacted['sessionCookie'], '[REDACTED]');
      // Non-sensitive diagnostics pass through untouched.
      expect(redacted['appliedCount'], 31);
    });
  });
}
