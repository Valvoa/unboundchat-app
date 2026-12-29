// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  test(
    '20 MiB rotation retains a day of active sync and text chat',
    () async {
      final directory = await Directory.systemTemp.createTemp('logging_burst_');
      addTearDown(() => directory.delete(recursive: true));
      final oldPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {};
      addTearDown(() => debugPrint = oldPrint);
      final file = await File('${directory.path}/app_logs.txt').create();
      final logger = AppLogger.forTesting(logFile: file);
      const minutes = 72 * 60;
      const entities = [
        'folder',
        'conversation',
        'message',
        'agent_run',
        'tool_data',
        'agent_memory',
        'cost_event',
      ];
      final run = LogValue.ref(LogRef.syncRun('mhel5bas00'));
      var events = 0;
      var totalBytes = 0;
      logger.installSessionSink((line) {
        events++;
        totalBytes += utf8.encode('$line\n').length;
      });

      // Two scheduler cycles/minute, traversing all seven entity types, with a
      // advancing cursor for each type, queue/realtime activity and one text request.
      // Replay 72 hours without sleeping, flushing each minute so real rotation
      // sees the same burst boundaries. No catch-up, attachments or error storm.
      for (var minute = 0; minute < minutes; minute++) {
        for (var cycle = 0; cycle < 2; cycle++) {
          logger.event(
            LogEvents.syncCycleStarted,
            fields: {'runRef': run, 'minute': LogValue.count(minute)},
          );
          logger.event(
            LogEvents.syncEngineActivityTrace,
            fields: {
              'runRef': run,
              'step': LogValue.token('pull'),
              'state': LogValue.token('syncing'),
            },
          );
          for (final entity in entities) {
            logger.event(
              LogEvents.syncEntityPullTrace,
              fields: {
                'runRef': run,
                'entityType': LogValue.token(entity),
                'phase': LogValue.token('query'),
                'mode': LogValue.token('overlap'),
                'querySinceMs': LogValue.number(1793271600000 + minute * 60000),
                'cursorMs': LogValue.number(1793271590000 + minute * 60000),
              },
            );
            logger.event(
              LogEvents.syncEntityPullTrace,
              fields: {
                'runRef': run,
                'entityType': LogValue.token(entity),
                'phase': LogValue.token('complete'),
                'total': LogValue.count(1),
                'pulled': LogValue.count(1),
                'conflicts': LogValue.count(0),
              },
            );
            logger.event(
              LogEvents.syncCursorAdvanceTrace,
              fields: {
                'runRef': run,
                'entityType': LogValue.token(entity),
                'nextSequence': LogValue.count(minute + 1),
              },
            );
          }
          logger.event(
            LogEvents.syncCycleAuditObserved,
            fields: {
              'runRef': run,
              'queuePending': LogValue.count(0),
              'orphanConvs': LogValue.count(0),
              'orphanMessages': LogValue.count(0),
              'orphanCosts': LogValue.count(0),
              'orphanAgentRuns': LogValue.count(0),
              'pushed': LogValue.count(1),
              'pulled': LogValue.count(1),
              'conflicts': LogValue.count(0),
            },
          );
          logger.event(
            LogEvents.syncCycleOk,
            fields: {
              'runRef': run,
              'pushed': LogValue.count(1),
              'pulled': LogValue.count(1),
              'conflicts': LogValue.count(0),
              'remaining': LogValue.count(0),
              'localChanges': LogValue.count(0),
              'serverCleanup': LogValue.count(0),
              'reminderRetries': LogValue.count(0),
              'deferredDependencies': LogValue.count(0),
              'healed': LogValue.count(0),
              'releasedAttachmentHolds': LogValue.count(0),
              'quarantined': LogValue.count(0),
              'pushMs': LogValue.count(30),
              'pullMs': LogValue.count(70),
              'attachMs': LogValue.count(0),
              'elapsedMs': LogValue.count(100),
            },
          );
        }
        for (var step = 0; step < 4; step++) {
          logger.event(
            LogEvents.syncEngineActivityTrace,
            fields: {
              'runRef': run,
              'step': LogValue.token('realtime_update'),
              'state': LogValue.token('healthy'),
            },
          );
        }
        for (var check = 0; check < 4; check++) {
          logger.event(
            LogEvents.syncScheduleDecisionTrace,
            fields: {
              'reason': LogValue.token('local_change'),
              'state': LogValue.token('ready'),
            },
          );
        }
        logger.event(
          LogEvents.chatMessageSendObserved,
          fields: {'messageCount': LogValue.count(1)},
        );
        logger.event(
          LogEvents.apiMessageStreamObserved,
          fields: {
            'elapsedMs': LogValue.count(1000),
            'tokenCount': LogValue.count(100),
          },
        );
        logger.event(
          LogEvents.apiMessageStreamRequestShapeTrace,
          fields: {
            'messageCount': LogValue.count(20),
            'attachmentCount': LogValue.count(0),
            'toolCount': LogValue.count(0),
            'stream': LogValue.flag(true),
          },
        );
        await logger.waitForPendingWrites();
      }
      final exported = await logger.getLogContent();
      final firstMinute = int.parse(
        RegExp(r'\bminute=(\d+)').firstMatch(exported)!.group(1)!,
      );
      final retainedHours = (minutes - firstMinute) / 60;
      var retainedBytes = 0;
      for (final source in [
        file,
        for (var i = 1; i <= 3; i++) File('${file.path}.$i'),
      ]) {
        retainedBytes += await source.length();
      }
      expect(await File('${file.path}.4').exists(), isFalse);
      expect(retainedBytes, lessThanOrEqualTo(20 * 1024 * 1024));
      expect(retainedHours, greaterThanOrEqualTo(24));
      expect(exported, contains('minute=${minutes - 1}'));
      expect(exported, contains('event=sync.entity_pull.trace'));
      // A stock-install trace must actually have been persisted, not filtered.
      expect(events, greaterThanOrEqualTo(minutes * 61));
      oldPrint(
        'RETENTION: minutes=$minutes events=$events bytes=$totalBytes '
        'bytesPerMinute=${(totalBytes / minutes).toStringAsFixed(1)} '
        'retainedBytes=$retainedBytes '
        'retainedHours=${retainedHours.toStringAsFixed(2)}',
      );
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
