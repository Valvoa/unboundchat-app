// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

typedef _Crumb = (String, String?, String?, Map<String, Object?>?);

void main() {
  Future<AppLogger> loggerInTempDir() async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-release-visible-breadcrumb-',
    );
    addTearDown(() async {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });
    final file = await File('${directory.path}/app_logs.txt').create();
    return AppLogger.forTesting(logFile: file);
  }

  List<_Crumb> recordCrumbs(AppLogger logger) {
    final crumbs = <_Crumb>[];
    logger.installBreadcrumbSink((id, {category, type, data}) {
      crumbs.add((id, category, type, data == null ? null : {...data}));
    });
    addTearDown(logger.clearBreadcrumbSink);
    return crumbs;
  }

  for (final event in [
    LogEvents.syncEncryptionKeyFailed,
    LogEvents.analyticsSentryCaptureDegraded,
  ]) {
    test('release-visible ${event.level.name} row forwards the breadcrumb '
        'of an ordinary row', () async {
      final logger = await loggerInTempDir();
      final crumbs = recordCrumbs(logger);
      expect(event.localOnly, isFalse);

      for (final releaseVisible in [false, true]) {
        logger.event(
          event,
          fields: {'step': LogValue.token('restore')},
          releaseVisible: releaseVisible,
        );
      }
      await logger.waitForPendingWrites();

      expect(crumbs, hasLength(2));
      expect(crumbs.first.$1, event.id);
      expect(crumbs.first.$4, {'step': 'restore'});
      final (id, category, type, data) = crumbs.last;
      expect((id, category, type), (event.id, 'app', 'default'));
      expect(data, crumbs.first.$4);
      expect(crumbs.first.$2, category);
      expect(crumbs.first.$3, type);
    });
  }

  test('release-visible info row that is not remote stays off the '
      'breadcrumb trail', () async {
    final logger = await loggerInTempDir();
    final crumbs = recordCrumbs(logger);
    const event = LogEvents.analyticsSentryCaptureQueueObserved;
    expect(event.remote, isFalse);
    expect(event.localOnly, isFalse);

    logger.event(event, releaseVisible: true);
    await logger.waitForPendingWrites();

    expect(crumbs, isEmpty);
  });

  test('release-visible local-only row forwards no breadcrumb', () async {
    final logger = await loggerInTempDir();
    final crumbs = recordCrumbs(logger);

    logger
      ..event(LogEvents.analyticsRemoteUploadDegraded, releaseVisible: true)
      ..event(
        LogEvents.syncEncryptionKeyFailed,
        releaseVisible: true,
        localOnly: true,
      );
    await logger.waitForPendingWrites();

    expect(crumbs, isEmpty);
  });

  for (final releaseVisible in [false, true]) {
    final visibility = releaseVisible ? 'release-visible' : 'ordinary';
    test('$visibility breadcrumb-degraded row never becomes a '
        'breadcrumb', () async {
      final logger = await loggerInTempDir();
      final crumbs = recordCrumbs(logger);

      logger.event(
        LogEvents.analyticsSentryBreadcrumbDegraded,
        error: StateError('breadcrumb refused'),
        releaseVisible: releaseVisible,
      );
      await logger.waitForPendingWrites();

      expect(crumbs, isEmpty);
      expect(
        await logger.getLogContent(),
        contains('event=${LogEvents.analyticsSentryBreadcrumbDegraded.id}'),
      );
    });
  }

  test('a sink that reports every breadcrumb as degraded is called once '
      'per row', () async {
    final logger = await loggerInTempDir();
    var calls = 0;
    // Mirrors SentryService.addBreadcrumb, which reports a refused breadcrumb
    // as a release-visible degraded row.
    logger.installBreadcrumbSink((id, {category, type, data}) {
      calls++;
      if (calls > 8) return;
      logger.event(
        LogEvents.analyticsSentryBreadcrumbDegraded,
        error: StateError('breadcrumb refused'),
        releaseVisible: true,
      );
    });
    addTearDown(logger.clearBreadcrumbSink);

    logger.event(LogEvents.syncEncryptionKeyFailed, releaseVisible: true);
    await logger.waitForPendingWrites();
    expect(calls, 1);

    logger.installBreadcrumbSink((id, {category, type, data}) {
      calls++;
      throw StateError('breadcrumb refused');
    });
    logger.event(LogEvents.syncEncryptionKeyFailed, releaseVisible: true);
    await logger.waitForPendingWrites();
    expect(calls, 2);

    final content = await logger.getLogContent();
    expect(
      'event=${LogEvents.analyticsSentryBreadcrumbDegraded.id}'.allMatches(
        content,
      ),
      hasLength(1),
    );
  });
}
