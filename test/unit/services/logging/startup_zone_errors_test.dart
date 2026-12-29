// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/startup_zone_errors.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Iterable<String> zoneErrorRecords(List<String> lines) =>
      lines.where((line) => line.contains('event=ui.zone_error.failed'));

  test('a zone error before startup services exist is recorded once', () {
    final lines = captureServiceFailureLogs();
    final reports = <Object>[];
    final handler = StartupZoneErrors<Object>().handler(
      (services, error, stack, _) => reports.add(error),
    );

    expect(
      () => handler(
        StateError('startup fixture'),
        StackTrace.fromString('#0 startupFixture (package:example/a.dart:1:1)'),
      ),
      returnsNormally,
    );

    final records = zoneErrorRecords(lines).toList();
    expect(records, hasLength(1), reason: lines.join('\n'));
    expect(records.single, contains('errorType=StateError'));
    expect(records.single, contains('stage=startup'));
    expect(reports, isEmpty);
  });

  test('after publish every zone error goes to the launch report alone', () {
    final lines = captureServiceFailureLogs();
    final zoneErrors = StartupZoneErrors<Object>();
    final reports = <(Object, Object, StackTrace)>[];
    final handler = zoneErrors.handler(
      (services, error, stack, _) => reports.add((services, error, stack)),
    );
    final services = Object();
    final error = StateError('startup fixture');
    final stack = StackTrace.current;

    zoneErrors.publish(services);
    handler(error, stack);

    expect(reports, hasLength(1));
    final (reported, reportedError, reportedStack) = reports.single;
    expect(reported, same(services));
    expect(reportedError, same(error));
    expect(reportedStack, same(stack));
    expect(zoneErrorRecords(lines), isEmpty);
  });

  test('the first check handles zone errors before and after publish', () {
    final lines = captureServiceFailureLogs();
    final zoneErrors = StartupZoneErrors<Object>();
    final checked = <Object>[];
    final reports = <Object>[];
    final handler = zoneErrors.handler(
      first: (error, stack) {
        checked.add(error);
        return error is StateError;
      },
      (services, error, stack, _) => reports.add(error),
    );
    final stack = StackTrace.fromString('#0 fixture (package:example/a.dart)');
    final early = StateError('startup fixture');
    final handled = StateError('startup fixture');
    final reported = ArgumentError('startup fixture');

    handler(early, stack);
    zoneErrors.publish(Object());
    handler(handled, stack);
    handler(reported, stack);

    expect(checked, [same(early), same(handled), same(reported)]);
    expect(reports, [same(reported)]);
    expect(zoneErrorRecords(lines), isEmpty, reason: lines.join('\n'));
  });

  group('error source', () {
    final stack = StackTrace.fromString('#0 fixture (package:example/a.dart)');

    test('a tagged unhandled error names its source in both phases', () async {
      final lines = captureServiceFailureLogs();
      final zoneErrors = StartupZoneErrors<Object>();
      final reports = <(Object, String?)>[];
      final handler = zoneErrors.handler(
        (services, error, stack, source) => reports.add((error, source)),
      );
      final early = StateError('startup fixture');
      final late = StateError('startup fixture');

      runZonedWithErrorSource(() {
        runWithErrorSource('window_callback', () {
          unawaited(Future<void>.error(early, stack));
        });
      }, handler);
      await pumpEventQueue();

      final records = zoneErrorRecords(lines).toList();
      expect(records, hasLength(1), reason: lines.join('\n'));
      expect(records.single, contains('source=window_callback'));
      expect(reports, isEmpty);

      zoneErrors.publish(Object());
      runZonedWithErrorSource(() {
        runWithErrorSource('window_callback', () {
          unawaited(Future<void>.error(late, stack));
        });
      }, handler);
      await pumpEventQueue();

      expect(reports, [(late, 'window_callback')]);
      expect(zoneErrorRecords(lines), hasLength(1));
    });

    test('an untagged unhandled error carries no source', () async {
      final lines = captureServiceFailureLogs();
      final zoneErrors = StartupZoneErrors<Object>();
      final reports = <(Object, String?)>[];
      final handler = zoneErrors.handler(
        (services, error, stack, source) => reports.add((error, source)),
      );
      final early = StateError('startup fixture');
      final late = StateError('startup fixture');

      runZonedWithErrorSource(() {
        unawaited(Future<void>.error(early, stack));
      }, handler);
      await pumpEventQueue();

      final records = zoneErrorRecords(lines).toList();
      expect(records, hasLength(1), reason: lines.join('\n'));
      expect(records.single, isNot(contains('source=')));

      zoneErrors.publish(Object());
      runZonedWithErrorSource(() {
        unawaited(Future<void>.error(late, stack));
      }, handler);
      await pumpEventQueue();

      expect(reports, [(late, null)]);
    });

    test('a tag outside the reviewed vocabulary is logged as unlisted', () {
      final lines = captureServiceFailureLogs();
      final handler = StartupZoneErrors<Object>().handler(
        (services, error, stack, source) {},
      );

      handler(StateError('startup fixture'), stack, 'window_callback');
      handler(StateError('startup fixture'), stack, 'other_callback');

      expect(zoneErrorRecords(lines), [
        contains('source=window_callback '),
        contains('source=unlisted '),
      ]);
    });

    test('a synchronous throw reaches the handler and returns null', () {
      final seen = <(Object, String?)>[];
      final error = StateError('startup fixture');

      final result = runZonedWithErrorSource<int>(
        () => throw error,
        (error, stack, source) => seen.add((error, source)),
      );

      expect(result, isNull);
      expect(seen, [(error, null)]);
      expect(runZonedWithErrorSource(() => 7, (_, _, _) {}), 7);
    });

    test('a throwing handler reaches the parent zone exactly once', () async {
      final parentErrors = <Object>[];
      final calls = <Object>[];
      final rethrown = StateError('startup fixture');
      final first = StateError('startup fixture');
      final replacement = ArgumentError('startup fixture');

      runZonedGuarded(() {
        runZonedWithErrorSource(
          () {
            unawaited(Future<void>.error(rethrown, stack));
            unawaited(Future<void>.error(first, stack));
          },
          (error, stack, source) {
            calls.add(error);
            if (identical(error, rethrown)) throw error;
            throw replacement;
          },
        );
      }, (error, stack) => parentErrors.add(error));
      await pumpEventQueue();

      expect(calls, [same(rethrown), same(first)]);
      expect(parentErrors, [same(rethrown), same(replacement)]);
    });

    test('a future from outside a tagged zone completes for code awaiting '
        'it inside', () async {
      final seen = <Object>[];
      late final Completer<int> outside;
      late final Completer<int> failing;
      final results = <Object>[];

      runZonedWithErrorSource(() {
        // Untagged, as a shared or cached future of the app would be.
        outside = Completer<int>();
        failing = Completer<int>();
        runWithErrorSource('window_callback', () async {
          results.add(await outside.future);
          try {
            await failing.future;
          } on StateError catch (error) {
            results.add(error);
          }
        });
      }, (error, stack, source) => seen.add(error));
      final failure = StateError('startup fixture');
      outside.complete(7);
      failing.completeError(failure, stack);
      await pumpEventQueue();

      expect(results, [7, same(failure)]);
      expect(seen, isEmpty);
    });

    test('the tag returns the result and lets a throw reach the caller', () {
      final error = StateError('startup fixture');

      expect(runWithErrorSource('window_callback', () => 7), 7);
      expect(
        () => runWithErrorSource<void>('window_callback', () => throw error),
        throwsA(same(error)),
      );
    });
  });
}
