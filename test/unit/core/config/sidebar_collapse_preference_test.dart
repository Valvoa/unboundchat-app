// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/sidebar_collapse_preference.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  test(
    'failed preference read leaves the layout default and logs the failure',
    () async {
      final logs = _captureLogs();
      final pending = Completer<SharedPreferences>();
      final container = _container(() => pending.future);
      expect(container.read(sidebarManualCollapseProvider), isNull);

      pending.completeError(StateError('preference backend unavailable'));
      await container.pump();

      expect(container.read(sidebarManualCollapseProvider), isNull);
      _expectFailure(logs, 'sidebar_preferences_load');
    },
  );

  for (final collapsed in [true, false]) {
    for (final throws in [false, true]) {
      final action = collapsed ? 'Collapse' : 'Expand';
      final rejection = throws ? 'exception' : 'false result';
      test(
        '$action choice is session-only after a rejected write ($rejection)',
        () async {
          final logs = _captureLogs();
          final prefs = _Preferences(saved: !collapsed);
          final container = _container(() async => prefs);
          final choice = container.read(sidebarManualCollapseProvider.notifier);
          await container.pump();
          expect(container.read(sidebarManualCollapseProvider), !collapsed);

          final started = prefs.nextWrite();
          final write = choice.setManual(collapsed);
          expect(container.read(sidebarManualCollapseProvider), collapsed);
          await started;
          if (throws) {
            prefs.writes.single.completeError(
              StateError('private sentinel'),
              StackTrace.fromString(
                '#0      sidebarWriteSentinel '
                '(package:unboundchat/sentinel.dart:7:3)',
              ),
            );
          } else {
            prefs.writes.single.complete(false);
          }
          await write;
          await container.pump();
          expect(container.read(sidebarManualCollapseProvider), collapsed);
          expect(prefs.values, [collapsed]);

          final restarted = _container(() async => prefs);
          restarted.read(sidebarManualCollapseProvider);
          await restarted.pump();
          expect(restarted.read(sidebarManualCollapseProvider), !collapsed);

          final failure = logs.singleWhere(
            (entry) => entry.contains('event=settings.persist_override.failed'),
          );
          const written =
              'event=settings.persist_override.failed '
              'phase=sidebar_preferences_write';
          if (throws) {
            // The thrown write keeps its type and stack, never its message.
            expect(
              failure.split('\n').first.trim(),
              endsWith('$written errorType=StateError'),
            );
            expect(
              failure,
              contains(
                '\n  Stack: #0      sidebarWriteSentinel '
                '(package:unboundchat/sentinel.dart:7:3)',
              ),
            );
            expect(failure, isNot(contains('private sentinel')));
          } else {
            expect(failure.trim(), endsWith(written));
          }
        },
      );
    }
  }

  test(
    'rapid taps write in order while the latest choice is already visible',
    () async {
      final prefs = _Preferences();
      final container = _container(() async => prefs);
      final choice = container.read(sidebarManualCollapseProvider.notifier);

      final firstStarted = prefs.nextWrite();
      final first = choice.setManual(true);
      final second = choice.setManual(false);
      expect(container.read(sidebarManualCollapseProvider), isFalse);
      await firstStarted;
      expect(prefs.values, [true]);

      final secondStarted = prefs.nextWrite();
      prefs.writes.single.complete(true);
      await first;
      await secondStarted;
      expect(prefs.values, [true, false]);
      prefs.writes.last.complete(true);
      await second;
      expect(container.read(sidebarManualCollapseProvider), isFalse);
    },
  );

  test(
    'a pending reveal keeps a late hidden choice out of the current session',
    () async {
      final prefs = _Preferences(saved: true);
      final pending = Completer<SharedPreferences>();
      final container = _container(() => pending.future);
      container
          .read(sidebarManualCollapseProvider.notifier)
          .reveal(autoCollapsed: false);

      pending.complete(prefs);
      await container.pump();
      expect(container.read(sidebarManualCollapseProvider), isFalse);
      expect(prefs.values, isEmpty);
      expect(prefs.saved, isTrue);
    },
  );
}

ProviderContainer _container(Future<SharedPreferences> Function() load) =>
    ProviderContainer.test(
      overrides: [sidebarPreferencesLoaderProvider.overrideWithValue(load)],
    );

List<String> _captureLogs() {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return logs;
}

void _expectFailure(List<String> logs, String phase, {int count = 1}) {
  expect(
    logs.where(
      (entry) =>
          entry.contains('event=settings.persist_override.failed') &&
          entry.contains('phase=$phase'),
    ),
    hasLength(count),
  );
}

class _Preferences extends Fake implements SharedPreferences {
  _Preferences({this.saved});

  final bool? saved;
  final values = <bool>[];
  final writes = <Completer<bool>>[];
  Completer<void>? _writeStarted;

  Future<void> nextWrite() => (_writeStarted = Completer<void>()).future;

  @override
  bool? getBool(String key) => saved;

  @override
  Future<bool> setBool(String key, bool value) {
    values.add(value);
    final completion = Completer<bool>();
    writes.add(completion);
    _writeStarted?.complete();
    _writeStarted = null;
    return completion.future;
  }
}
