// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  late Directory directory;
  late File logFile;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'unboundchat-pre-init-log-',
    );
    logFile = File('${directory.path}/app_logs.txt');
    await logFile.create();
  });

  tearDown(() async {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });

  test(
    'pre-init error is persisted after init with its original format',
    () async {
      final logger = AppLogger.forTesting(logFile: logFile, initialized: false);
      final stack = StackTrace.fromString(
        '#0 startupProbe (package:unboundchat/main.dart:1:2)',
      );

      logger.error(
        'startup probe failed',
        StateError('disk unavailable'),
        stack,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final initializationStartedAt = DateTime.now();

      await logger.init();
      await logger.waitForPendingWrites();

      final content = await logFile.readAsString();
      expect(content, contains('startup probe failed'));
      expect(content, contains('Error type: StateError'));
      expect(content, isNot(contains('disk unavailable')));
      expect(content, contains('startupProbe'));

      final timestamp = RegExp(r'^\[([^\]]+)\]').firstMatch(content)!.group(1)!;
      expect(
        DateTime.parse(timestamp).isBefore(initializationStartedAt),
        isTrue,
      );

      final immediateFile = File('${directory.path}/immediate_logs.txt');
      await immediateFile.create();
      final immediateLogger = AppLogger.forTesting(logFile: immediateFile);
      immediateLogger.error(
        'startup probe failed',
        StateError('disk unavailable'),
        stack,
      );
      await immediateLogger.waitForPendingWrites();

      expect(
        _normalizeTimestamp(content),
        _normalizeTimestamp(await immediateFile.readAsString()),
      );
    },
  );

  test('overflow coalesces legacy entries without retaining content', () async {
    final logger = AppLogger.forTesting(logFile: logFile, initialized: false);

    for (var index = 0; index < 66; index++) {
      logger.info('pre_init_entry_${index.toString().padLeft(3, '0')}');
    }

    await logger.init();
    await logger.waitForPendingWrites();

    final content = await logFile.readAsString();
    expect(
      content,
      contains(
        'event=performance.logger_storage.degraded phase=pre_init_buffer count=2 coalesced=true source=legacy',
      ),
    );
    expect(content, isNot(contains('pre_init_entry_000')));
    expect(content, isNot(contains('pre_init_entry_001')));
    for (var index = 2; index < 66; index++) {
      expect(
        content,
        contains('pre_init_entry_${index.toString().padLeft(3, '0')}'),
      );
    }
  });

  test(
    'overflow preserves early failure identity and exact occurrence count',
    () async {
      final logger = AppLogger.forTesting(logFile: logFile, initialized: false);
      for (var index = 0; index < 100; index++) {
        logger.event(
          LogEvents.performanceStartupStepFailed,
          fields: {'step': LogValue.token('auth_restore')},
          error: StateError('PRIVATE_OVERFLOW_CONTENT_$index'),
        );
      }
      for (var index = 0; index < 64; index++) {
        logger.info('noise_$index');
      }
      await logger.init();
      await logger.waitForPendingWrites();
      final content = await logFile.readAsString();
      expect(
        content,
        contains('event=performance.startup_step.failed count=100'),
      );
      expect(content, isNot(contains('PRIVATE_OVERFLOW_CONTENT')));
    },
  );

  test('pre-init overflow ignores step tokens in error detail', () async {
    final logger = AppLogger.forTesting(logFile: logFile, initialized: false);
    const event = LogEvents.performanceStartupStepFailed;
    logger.event(
      event,
      error: StateError('synthetic step=auth_restore detail'),
      localErrorDetail: true,
      localOnly: true,
    );
    for (var index = 0; index < 64; index++) {
      logger.info('overflow filler');
    }

    await logger.init();
    await logger.waitForPendingWrites();

    final eventPrefix = 'event=${event.id} ';
    final summary = (await logFile.readAsLines()).singleWhere(
      (line) => line.contains(eventPrefix),
    );
    expect(summary.split(eventPrefix).last, 'count=1 coalesced=true');
  });

  test(
    'overflow distinguishes startup failure owners without retaining arbitrary fields',
    () async {
      final logger = AppLogger.forTesting(logFile: logFile, initialized: false);
      const event = LogEvents.performanceStartupStepFailed;
      logger.event(
        event,
        fields: {'step': LogValue.token('first_launch_metric')},
        localOnly: true,
      );
      for (final step in ['auth_restore', 'local_data', 'PRIVATE_CONTENT']) {
        for (var index = 0; index < 70; index++) {
          logger.event(
            LogEvents.performanceStartupStepFailed,
            fields: {
              'step': LogValue.token(step),
              'detail': LogValue.token('PRIVATE_CONTENT_$index'),
            },
          );
        }
      }
      for (var index = 0; index < 64; index++) {
        logger.info('noise_$index');
      }
      await logger.init();
      await logger.waitForPendingWrites();
      final content = await logFile.readAsString();
      expect(
        content
            .split('\n')
            .map((line) => line.split('[PERFORMANCE] ').last)
            .where(
              (payload) => payload.startsWith('event=${event.id} count=1 '),
            ),
        ['event=${event.id} count=1 step=first_launch_metric coalesced=true'],
      );
      expect(
        content,
        contains(
          'event=performance.startup_step.failed count=70 step=auth_restore',
        ),
      );
      expect(
        content,
        contains(
          'event=performance.startup_step.failed count=70 step=local_data',
        ),
      );
      expect(content, isNot(contains('PRIVATE_CONTENT')));
      final metadata = await logger.getSupportLogContent();
      expect(metadata, contains('count=70 step=auth_restore'));
      expect(metadata, contains('count=70 step=local_data'));
      expect(metadata, isNot(contains('PRIVATE_CONTENT')));
    },
  );

  test('pre-init structured startup failure survives initialization', () async {
    final logger = AppLogger.forTesting(logFile: logFile, initialized: false);

    logger.event(
      LogEvents.performanceStartupStepFailed,
      fields: {'step': LogValue.token('first_launch_metric')},
      error: StateError('metric failed'),
      stackTrace: StackTrace.fromString(
        '#0 markFirstLaunch (package:unboundchat/main.dart:1:2)',
      ),
      localErrorDetail: true,
    );

    await logger.init();
    await logger.waitForPendingWrites();

    final content = await logFile.readAsString();
    expect(
      content,
      contains(
        '[PERFORMANCE] event=performance.startup_step.failed '
        'step=first_launch_metric errorType=StateError\n'
        '  Error type: StateError\n',
      ),
    );
    expect(content, isNot(contains('metric failed')));
    expect(content, contains('markFirstLaunch'));
  });

  test('pre-init structured error detail is omitted by default', () async {
    final logger = AppLogger.forTesting(logFile: logFile, initialized: false);

    logger.event(
      LogEvents.performanceStartupStepFailed,
      fields: {'step': LogValue.token('first_launch_metric')},
      error: StateError('metric detail omitted'),
      stackTrace: StackTrace.fromString(
        '#0 markFirstLaunch (package:unboundchat/main.dart:1:2)',
      ),
    );

    await logger.init();
    await logger.waitForPendingWrites();

    final content = await logFile.readAsString();
    expect(
      content,
      contains(
        '[PERFORMANCE] event=performance.startup_step.failed '
        'step=first_launch_metric errorType=StateError\n'
        '  Stack: #0 markFirstLaunch',
      ),
    );
    expect(content, isNot(contains('Error type:')));
    expect(content, isNot(contains('Error:')));
    expect(content, isNot(contains('metric detail omitted')));
  });

  test(
    'post-init entries still write immediately without a buffer note',
    () async {
      final logger = AppLogger.forTesting(logFile: logFile);

      logger.info('post_init_entry');
      await logger.waitForPendingWrites();

      final content = await logFile.readAsString();
      expect(content, contains('post_init_entry'));
      expect(content, isNot(contains('Pre-initialization log buffer')));
    },
  );
}

String _normalizeTimestamp(String content) {
  return content
      .split('\n')
      .where(
        (line) => !line.contains('event=performance.logger_storage.observed'),
      )
      .join('\n')
      .replaceFirst(RegExp(r'^\[[^\]]+\]'), '[<timestamp>]');
}
