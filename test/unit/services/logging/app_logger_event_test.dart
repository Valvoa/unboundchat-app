// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

void main() {
  Future<AppLogger> loggerInTempDir() async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-event-log-',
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

  test('fields retain order and error text is omitted locally', () async {
    final logger = await loggerInTempDir();
    const secret = 'SECRET_LOOKING_ERROR_MESSAGE_7f4d2a';

    logger.event(
      LogEvents.chatSendMessageFailed,
      fields: {
        'attempted': LogValue.count(42),
        'elapsedMs': LogValue.elapsed(const Duration(seconds: 8)),
      },
      error: StateError(secret),
      localErrorDetail: true,
    );
    await logger.waitForPendingWrites();

    final content = await logger.getLogContent();
    expect(
      content,
      matches(
        RegExp(
          r'\[CHAT\] event=chat\.send_message\.failed '
          r'attempted=42 elapsedMs=8000 errorType=StateError\n'
          r'  Error type: StateError$',
          multiLine: true,
        ),
      ),
    );
    expect(content, isNot(contains(secret)));
  });

  test('event error detail is omitted by default', () async {
    final logger = await loggerInTempDir();
    const secret = 'SECRET_LOOKING_OMITTED_ERROR_9b7e3c';

    logger.event(
      LogEvents.chatSendMessageFailed,
      fields: {
        'attempted': LogValue.count(42),
        'elapsedMs': LogValue.elapsed(const Duration(seconds: 8)),
      },
      error: StateError(secret),
    );
    await logger.waitForPendingWrites();

    final content = await logger.getLogContent();
    expect(
      content,
      matches(
        RegExp(
          r'\[CHAT\] event=chat\.send_message\.failed '
          r'attempted=42 elapsedMs=8000 errorType=StateError$',
          multiLine: true,
        ),
      ),
    );
    expect(content, isNot(contains('Error type:')));
    expect(content, isNot(contains('Error:')));
    expect(content, isNot(contains(secret)));
    expect(content, isNot(contains('Bad state:')));
  });

  test('model catalog ids survive structured validation and export', () async {
    final logger = await loggerInTempDir();
    for (final modelId in [
      'openai/gpt-4o-mini',
      'cohere/north-mini-code:free',
      'vendor/${'m' * 153}',
    ]) {
      expect(LogValue.modelId(modelId).encoded, modelId);
      logger.event(
        LogEvents.chatSendMessageFailed,
        fields: {
          'modelId': LogValue.modelId(modelId),
          'model': LogValue.modelId(modelId),
        },
      );
    }
    await logger.waitForPendingWrites();
    final content = await logger.getLogContent();
    final projected = AppLogger.projectSupportLogMetadata(content);
    for (final modelId in [
      'openai/gpt-4o-mini',
      'cohere/north-mini-code:free',
      'vendor/${'m' * 153}',
    ]) {
      expect(content, contains('modelId=$modelId'));
      expect(projected, contains('modelId=$modelId'));
      expect(projected, contains('model=$modelId'));
    }
  });

  test('long event error text is omitted entirely', () async {
    final logger = await loggerInTempDir();
    final hugeDetail = List.filled(2000, 'A').join();

    logger.event(
      LogEvents.chatSendMessageFailed,
      error: StateError('diagnostic prefix $hugeDetail'),
      localErrorDetail: true,
    );
    await logger.waitForPendingWrites();

    final content = await logger.getLogContent();
    expect(
      content,
      contains(
        'event=chat.send_message.failed errorType=StateError\n'
        '  Error type: StateError\n',
      ),
    );
    expect(content, isNot(contains('diagnostic prefix')));
    expect(content, isNot(contains('  Error:')));
    expect(content, isNot(contains('(truncated')));
    expect(content.length, lessThan(2000));
  });

  test('event error text omits credential canaries', () async {
    final logger = await loggerInTempDir();
    const secret = 'sk-proj-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

    logger.event(
      LogEvents.chatSendMessageFailed,
      error: StateError('provider rejected $secret'),
      localErrorDetail: true,
    );
    await logger.waitForPendingWrites();

    final content = await logger.getLogContent();
    expect(content, contains('Error type: StateError'));
    expect(content, isNot(contains('provider rejected')));
    expect(content, isNot(contains(secret)));
  });

  test('release-visible event errors keep the local error type', () async {
    final logger = await loggerInTempDir();
    logger.updateSettings(const LogSettings(loggingEnabled: false));

    logger.event(
      LogEvents.chatSendMessageFailed,
      error: StateError('release checkpoint failed'),
      releaseVisible: true,
      localErrorDetail: true,
    );
    await logger.waitForPendingWrites();

    final content = await logger.getLogContent();
    expect(
      content,
      contains(
        'event=chat.send_message.failed errorType=StateError\n'
        '  Error type: StateError\n',
      ),
    );
    expect(content, isNot(contains('release checkpoint failed')));
  });

  test('release-visible event error detail is omitted by default', () async {
    final logger = await loggerInTempDir();
    logger.updateSettings(const LogSettings(loggingEnabled: false));

    logger.event(
      LogEvents.chatSendMessageFailed,
      error: StateError('release checkpoint omitted'),
      releaseVisible: true,
    );
    await logger.waitForPendingWrites();

    final content = await logger.getLogContent();
    expect(
      content,
      matches(
        RegExp(
          r'\[CHAT\] event=chat\.send_message\.failed errorType=StateError$',
          multiLine: true,
        ),
      ),
    );
    expect(content, isNot(contains('Error type:')));
    expect(content, isNot(contains('Error:')));
    expect(content, isNot(contains('release checkpoint omitted')));
  });

  test('outcome drives warning and error levels', () async {
    final logger = await loggerInTempDir();

    logger.event(LogEvents.chatNewChatAdmissionDegraded);
    logger.event(LogEvents.chatSendMessageFailed);
    await logger.waitForPendingWrites();

    final lines = const LineSplitter()
        .convert(await logger.getLogContent())
        .where((line) => line.contains(' event='))
        .toList();
    expect(lines, hasLength(2));
    expect(lines[0], matches(RegExp(r'\]\s+WARNING\s+\[CHAT\] event=')));
    expect(lines[1], matches(RegExp(r'\]\s+ERROR\s+\[CHAT\] event=')));
  });

  test(
    'release visibility bypasses settings suppression only when set',
    () async {
      final logger = await loggerInTempDir();
      logger.updateSettings(const LogSettings(loggingEnabled: false));

      logger.event(LogEvents.chatNewChatAdmissionDegraded);
      await logger.waitForPendingWrites();
      final logFile = File((await logger.getLogFilePath())!);
      final suppressed = await logFile.readAsString();
      expect(suppressed, contains('event=settings.logging_mode.observed'));
      expect(
        suppressed,
        isNot(contains('event=chat.new_chat_admission.degraded')),
      );

      logger.event(
        LogEvents.chatNewChatAdmissionDegraded,
        releaseVisible: true,
      );
      await logger.waitForPendingWrites();
      expect(
        await logFile.readAsString(),
        contains('event=chat.new_chat_admission.degraded'),
      );
    },
  );

  test('recovery, sync, and event lines survive projection in order', () {
    const recoveryLine =
        '[2026-07-27 10:11:10.345] INFO    [RECOVERY] '
        'operation=legacy_guest_import stage=read_database status=observed '
        'elapsedMs=2 count=1';
    const syncLine =
        '[2026-07-27 10:11:11.345] ERROR   [SYNC] '
        'operation=attachment_sync stage=download status=failed '
        'elapsedMs=8000 completed=1 total=42 failed=1 '
        'errorCode=put_timeout';
    const eventLine =
        '[2026-07-27 10:11:12.345] WARNING [SYNC] '
        'event=sync.push.timed_out elapsedMs=8000 attempted=42 '
        'errorType=TimeoutException';

    final projected = AppLogger.projectSupportLogMetadata(
      '$recoveryLine\n$syncLine\n$eventLine',
    );

    expect(
      projected,
      '[2026-07-27 10:11:10.345] INFO [RECOVERY] '
      'operation=legacy_guest_import stage=read_database status=observed '
      'elapsedMs=2 count=1\n'
      '[2026-07-27 10:11:11.345] ERROR [SYNC] '
      'operation=attachment_sync stage=download status=failed '
      'elapsedMs=8000 completed=1 total=42 failed=1 '
      'errorCode=put_timeout\n'
      '$eventLine',
    );
  });

  test('projector drops hand-forged event values outside the grammar', () {
    const forged =
        '[2026-07-27 10:11:12.345] WARNING [SYNC] '
        'event=sync.push.timed_out reason=has space';

    for (final content in [
      forged,
      forged.replaceFirst('reason=has space', 'reason=vendor/model'),
      forged.replaceFirst('reason=has space', 'model=/home/private/file'),
      forged.replaceFirst('reason=has space', 'model=vendor/${'m' * 154}'),
    ]) {
      expect(
        AppLogger.projectSupportLogMetadata(content),
        'No diagnostic metadata available',
      );
    }
  });
}
