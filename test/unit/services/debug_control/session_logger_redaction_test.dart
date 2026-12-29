// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/debug_control/log_ring_buffer.dart';
import 'package:unboundchat/services/debug_control/session_logger.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:dio/dio.dart';

void main() {
  test('network interceptor errors emit safe structured diagnostics', () async {
    final failureLogs = captureServiceFailureLogs();
    final logger = SessionLogger(ringBuffer: LogRingBuffer());
    final handler = _ObservedErrorHandler();
    final forwarded = expectLater(handler.result, throwsA(anything));
    logger.dioInterceptor.onError(
      DioException(
        requestOptions: RequestOptions(path: '/fixture'),
        error: StateError('private-failure-content'),
      ),
      handler,
    );
    await forwarded;
    expectServiceFailureLog(
      failureLogs,
      event: 'api.provider.failed',
      source: 'session_logger',
    );
  });

  group('SessionLogger redaction', () {
    test('recovery command parameters never reach session artifacts', () async {
      final logger = SessionLogger(ringBuffer: LogRingBuffer());
      await logger.start();
      final dir = logger.sessionDir!;
      addTearDown(() => dir.delete(recursive: true));
      for (final phrase in <Object>[
        'synthetic recovery sentinel',
        ['synthetic', 'recovery', 'sentinel'],
      ]) {
        logger.writeSession('command', {
          'id': 7,
          'method': 'app.signInWithRecoveryPhrase',
          'params': {'phrase': phrase, 'extra': 'private-command-sentinel'},
        });
      }
      await logger.stop();
      final artifact = await File('${dir.path}/session.jsonl').readAsString();
      expect(artifact, isNot(contains('synthetic')));
      expect(artifact, isNot(contains('private-command-sentinel')));
      expect(artifact, contains('app.signInWithRecoveryPhrase'));
      expect(artifact, contains('[REDACTED]'));
    });

    test('redacts structured JSON sinks before writing artifacts', () async {
      final logger = SessionLogger(ringBuffer: LogRingBuffer());
      await logger.start();
      final sessionDir = logger.sessionDir!;

      const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYW5vbiJ9.c2lnbmF0dXJl';
      const openAiKey = 'sk-abcdefghijklmnopqrstuvwxyz';
      const googleKey = 'AIzaSyA1234567890abcdefghijklmnopqrstuvwxyz';
      const email = 'person@example.com';
      const windowsPath = r'C:\Users\example\AppData\Local\chatapp\db.sqlite';

      logger.writeSession('command', {
        'url': 'https://example.test/run?api_key=$openAiKey&ok=true',
        'email': email,
        'path': windowsPath,
      });
      logger.writeNetwork({
        'host': 'example.test',
        'query': {'auth_token': jwt, 'ok': 'true'},
        'headers': {'authorization': 'Bearer $jwt', 'x-public': email},
      });
      logger.writeFinding(
        severity: 'warning',
        area: 'redaction',
        description: 'found $googleKey in $windowsPath',
        repro: ['login as $email'],
      );
      logger.writeStep({
        'stepNumber': 1,
        'action': 'type $openAiKey',
        'logSlice': ['Bearer $jwt'],
      });
      logger.writeLoggingSuggestion(
        location: windowsPath,
        trigger: email,
        suggestedLog: 'do not log $googleKey',
        severity: 'high',
      );
      logger.setRemoteCleanupSummary({'token': jwt, 'path': windowsPath});

      await logger.stop();

      final artifactNames = [
        'session.jsonl',
        'network.jsonl',
        'findings.jsonl',
        'steps.jsonl',
        'logging-suggestions.jsonl',
        'manifest.json',
      ];
      final combined = await Future.wait(
        artifactNames.map(
          (name) => File(
            '${sessionDir.path}${Platform.pathSeparator}$name',
          ).readAsString(),
        ),
      ).then((parts) => parts.join('\n'));

      expect(combined, contains('[REDACTED]'));
      expect(combined, contains('[EMAIL_REDACTED]'));
      expect(combined, contains('[USER_REDACTED]'));
      expect(combined, isNot(contains(openAiKey)));
      expect(combined, isNot(contains(googleKey)));
      expect(combined, isNot(contains(jwt)));
      expect(combined, isNot(contains(email)));
      expect(combined, isNot(contains('marko')));
      expect(combined, isNot(contains('api_key=$openAiKey')));

      await sessionDir.delete(recursive: true);
    });
  });
}

class _ObservedErrorHandler extends ErrorInterceptorHandler {
  Future<Object> get result => future;
}
