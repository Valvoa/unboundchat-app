// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  test(
    'stable codes win while uncoded fallback categories remain counted',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-error-taxonomy-log-',
      );
      addTearDown(() async {
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      });
      final logFile = File('${directory.path}/app_logs.txt');
      await logFile.create();
      final logger = AppLogger.forTesting(logFile: logFile);
      final lines = <String>[];
      logger.installSessionSink(lines.add);
      addTearDown(logger.clearSessionSink);

      logger.error(
        'coded failure',
        OpenRouterException(
          'rate limit fallback bait',
          code: ApiErrorCode.rateLimit,
        ),
      );
      logger.error('timeout failure', StateError('request timeout'));
      logger.error('network failure', StateError('socket connection closed'));
      logger.error('auth failure', StateError('401 invalid api key'));
      logger.error('rate-limit failure', StateError('429 rate limit'));
      logger.error('missing error');

      final stats = logger.getSessionStats();
      final errorTypes = stats['error_types'] as Map<String, int>;
      expect(errorTypes[AppErrorCode.providerRateLimited], 1);
      expect(errorTypes['rate_limit'], 1);
      expect(errorTypes['timeout'], 1);
      expect(errorTypes['network'], 1);
      expect(errorTypes['auth'], 1);
      expect(errorTypes['unknown'], 1);
      expect(stats['uncoded_errors'], 4);

      logger.logSessionSummary();
      await logger.waitForPendingWrites();
      final summary = lines.last;
      expect(summary, contains('event=performance.session_summary.observed'));
      expect(summary, contains('errorTypes=6'));
      expect(summary, contains('errorOccurrences=6'));
      expect(summary, contains('uncodedErrors=4'));
    },
  );

  test('structured event errors have legacy error-stat parity', () async {
    Future<AppLogger> loggerInTempDir(String label) async {
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-error-stat-parity-$label-',
      );
      addTearDown(() async {
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      });
      final logFile = File('${directory.path}/app_logs.txt');
      await logFile.create();
      return AppLogger.forTesting(logFile: logFile);
    }

    final legacyLogger = await loggerInTempDir('legacy');
    final eventLogger = await loggerInTempDir('event');
    final legacyCoded = OpenRouterException(
      'coded legacy failure',
      code: ApiErrorCode.rateLimit,
    );
    final eventCoded = OpenRouterException(
      'coded event failure',
      code: ApiErrorCode.rateLimit,
    );

    legacyLogger.error('coded failure', legacyCoded);
    legacyLogger.error('timeout failure', StateError('request timeout'));
    eventLogger.event(LogEvents.chatSendMessageFailed, error: eventCoded);
    eventLogger.event(
      LogEvents.chatSendMessageFailed,
      error: StateError('request timeout'),
    );

    final legacyStats = legacyLogger.getSessionStats();
    final eventStats = eventLogger.getSessionStats();
    expect(eventStats['error_types'], legacyStats['error_types']);
    expect(eventStats['uncoded_errors'], legacyStats['uncoded_errors']);
    expect(eventStats['error_types'], {
      AppErrorCode.providerRateLimited: 1,
      'timeout': 1,
    });
    expect(eventStats['uncoded_errors'], 1);
    await legacyLogger.waitForPendingWrites();
    await eventLogger.waitForPendingWrites();
    final eventOutput = await eventLogger.getLogContent();
    expect(
      eventOutput,
      contains(
        'event=chat.send_message.failed providerCode=rate_limit '
        'reason=rate_limited '
        'errorCode=provider_rate_limited errorType=ApplicationError',
      ),
    );
    expect(
      RegExp(
        r'event=chat\.send_message\.failed'
        r'(?: [a-z][A-Za-z0-9]{0,31}=[A-Za-z0-9_.+-]{1,80})*'
        r' errorType=(?:ApplicationError|StateError)$',
        multiLine: true,
      ).allMatches(eventOutput),
      hasLength(2),
    );
    expect(eventOutput, isNot(contains('Error type:')));
    expect(eventOutput, isNot(contains('Error:')));
    expect(eventOutput, isNot(contains('coded event failure')));
    expect(eventOutput, isNot(contains('request timeout')));
  });
}
