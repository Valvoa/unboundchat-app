// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/errors/exceptions.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/utils/guarded_action.dart';

void main() {
  late List<String> emittedLines;

  setUp(() {
    emittedLines = [];
    AppLogger.instance.installSessionSink(emittedLines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  Future<BuildContext> pumpHarness(WidgetTester tester) async {
    late BuildContext actionContext;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                actionContext = context;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );
    return actionContext;
  }

  testWidgets('immediate UI failure logs once without private exception text', (
    tester,
  ) async {
    reportActionFailure(
      event: LogEvents.uiHermesSetupCopyFailed,
      errorCode: AppErrorCode.clipboardWriteFailed,
      error: StateError('private clipboard content'),
      stackTrace: StackTrace.current,
    );
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('event=ui.hermes_setup_copy.failed'),
        contains('errorType=StateError'),
        contains('errorCode=clipboard_write_failed'),
      ),
    );
    expect(emittedLines.single, isNot(contains('private clipboard content')));
  });

  testWidgets('success returns value and clears busy without feedback or log', (
    tester,
  ) async {
    final context = await pumpHarness(tester);
    final busyStates = <bool>[];

    final result = await runGuardedAction<int>(
      context,
      event: LogEvents.uiActionFailed,
      action: () async => 42,
      setBusy: busyStates.add,
      failureMessage: (l10n) => l10n.failedToSend,
    );
    await tester.pump();

    expect(result, 42);
    expect(busyStates, [true, false]);
    expect(emittedLines, isEmpty);
    expect(find.byType(MaterialBanner), findsNothing);
    expect(find.text('Failed to send'), findsNothing);
  });

  testWidgets('throw clears busy, logs once, and shows one error surface', (
    tester,
  ) async {
    final context = await pumpHarness(tester);
    final busyStates = <bool>[];

    final result = await runGuardedAction<int>(
      context,
      event: LogEvents.uiActionFailed,
      action: () async => throw StateError('test failure'),
      setBusy: busyStates.add,
      failureMessage: (l10n) => l10n.failedToSend,
    );
    await tester.pump();

    expect(result, isNull);
    expect(busyStates, [true, false]);
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('event=ui.guarded_action.failed'),
        contains('timedOut=false'),
        contains('errorType=StateError'),
      ),
    );
    expect(find.byType(MaterialBanner), findsOneWidget);
    expect(find.text('Failed to send'), findsOneWidget);
  });

  testWidgets('timeout clears busy, logs once, and shows one error surface', (
    tester,
  ) async {
    final context = await pumpHarness(tester);
    final busyStates = <bool>[];
    final pending = Completer<int>();

    final resultFuture = runGuardedAction<int>(
      context,
      event: LogEvents.uiActionTimedOut,
      action: () => pending.future,
      within: const Duration(milliseconds: 5),
      setBusy: busyStates.add,
      failureMessage: (l10n) => l10n.failedToSend,
    );
    await tester.pump(const Duration(milliseconds: 10));
    final result = await resultFuture;
    await tester.pump();

    expect(result, isNull);
    expect(busyStates, [true, false]);
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('event=ui.guarded_action.timed_out'),
        contains('timedOut=true'),
        contains('errorType=TimeoutException'),
      ),
    );
    expect(find.byType(MaterialBanner), findsOneWidget);
    expect(find.text('Failed to send'), findsOneWidget);
  });

  testWidgets('a success delivered after unmount is an observation, not a '
      'failure', (tester) async {
    // Navigating away during a slow action must not manufacture an ERROR.
    // The action succeeded; only the delivery was abandoned. Reporting this
    // as a failure would flood the log on ordinary navigation.
    final action = Completer<int>();
    final key = GlobalKey<_GuardedHarnessState>();
    await tester.pumpWidget(_testApp(_GuardedHarness(key: key)));

    final resultFuture = key.currentState!.run(action.future);
    await tester.pump();

    await tester.pumpWidget(const SizedBox.shrink());
    action.complete(7);
    await tester.pump();

    expect(await resultFuture, isNull);
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      contains('event=ui.guarded_action.observed'),
      reason: 'abandonment must not be reported as ui.guarded_action.failed',
    );
    expect(emittedLines.single, contains('INFO'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('unmounting in flight is safe and still logs the failure', (
    tester,
  ) async {
    final action = Completer<int>();
    final key = GlobalKey<_GuardedHarnessState>();
    await tester.pumpWidget(_testApp(_GuardedHarness(key: key)));

    final resultFuture = key.currentState!.run(action.future);
    await tester.pump();
    expect(key.currentState!.busyStates, [true]);

    await tester.pumpWidget(const SizedBox.shrink());
    action.completeError(StateError('failed after dispose'));
    await tester.pump();
    final result = await resultFuture;

    expect(result, isNull);
    expect(emittedLines, hasLength(1));
    expect(emittedLines.single, contains('event=ui.guarded_action.failed'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('silent failure logs without showing feedback', (tester) async {
    final context = await pumpHarness(tester);

    final result = await runGuardedAction<int>(
      context,
      event: LogEvents.uiActionFailed,
      action: () async => throw StateError('silent test failure'),
      failureMessage: (l10n) => l10n.failedToSend,
      silent: true,
    );
    await tester.pump();

    expect(result, isNull);
    expect(emittedLines, hasLength(1));
    expect(find.byType(MaterialBanner), findsNothing);
    expect(find.text('Failed to send'), findsNothing);
  });

  testWidgets('null failure message logs without showing feedback', (
    tester,
  ) async {
    final context = await pumpHarness(tester);

    final result = await runGuardedAction<int>(
      context,
      event: LogEvents.uiActionFailed,
      action: () async => throw StateError('owned UI failure'),
    );
    await tester.pump();

    expect(result, isNull);
    expect(emittedLines, hasLength(1));
    expect(find.byType(MaterialBanner), findsNothing);
  });

  testWidgets('retry label and callback create an actionable banner', (
    tester,
  ) async {
    final context = await pumpHarness(tester);
    var retryCount = 0;

    await runGuardedAction<int>(
      context,
      event: LogEvents.uiActionFailed,
      action: () async => throw StateError('retryable failure'),
      failureMessage: (l10n) => l10n.failedToSend,
      retryLabel: (l10n) => l10n.retry,
      onRetry: () async {
        retryCount++;
      },
    );
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pump();

    expect(retryCount, 1);
  });

  testWidgets('detached action logs failure without an unhandled error', (
    tester,
  ) async {
    runDetachedAction(
      event: LogEvents.uiActionFailed,
      action: () {
        throw StateError('detached failure');
      },
      within: const Duration(milliseconds: 20),
    );
    await tester.pump();
    await tester.pump();

    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('event=ui.guarded_action.failed'),
        contains('timedOut=false'),
        contains('errorType=StateError'),
      ),
    );
    expect(tester.takeException(), isNull);
  });
}

Widget _testApp(Widget home) {
  return ProviderScope(
    child: MaterialApp(
      theme: AppTheme.light,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: home),
    ),
  );
}

final class _GuardedHarness extends StatefulWidget {
  const _GuardedHarness({super.key});

  @override
  State<_GuardedHarness> createState() => _GuardedHarnessState();
}

final class _GuardedHarnessState extends State<_GuardedHarness> {
  final busyStates = <bool>[];
  var _busy = false;

  Future<int?> run(Future<int> action) {
    return runGuardedAction<int>(
      context,
      event: LogEvents.uiActionFailed,
      action: () => action,
      setBusy: (busy) {
        setState(() {
          _busy = busy;
          busyStates.add(busy);
        });
      },
      failureMessage: (l10n) => l10n.failedToSend,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Text(_busy ? 'busy' : 'idle');
  }
}
