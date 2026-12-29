// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/shared/widgets/async_value_view.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/empty_state.dart';

void main() {
  const subjectKey = ValueKey('async-value-view-subject');
  late List<String> emittedLines;

  setUp(() {
    emittedLines = [];
    AppLogger.instance.installSessionSink(emittedLines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  Future<void> pumpValue(
    WidgetTester tester,
    AsyncValue<int> value, {
    Widget Function()? loading,
    AsyncErrorStyle style = AsyncErrorStyle.inline,
    VoidCallback? onRetry,
    String? invisibleBecause,
    Map<String, LogValue>? fields,
    Widget Function()? degradedInstead,
    String? degradedBecause,
    Key? subtreeKey = subjectKey,
  }) {
    return tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: KeyedSubtree(
              key: subtreeKey,
              child: value.view(
                data: (number) => Text('value: $number'),
                loading: loading,
                event: LogEvents.uiSectionUnavailable,
                style: style,
                onRetry: onRetry,
                invisibleBecause: invisibleBecause,
                fields: fields,
                degradedInstead: degradedInstead,
                degradedBecause: degradedBecause,
              ),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('data renders the child without logging', (tester) async {
    await pumpValue(tester, const AsyncValue<int>.data(7));

    expect(find.text('value: 7'), findsOneWidget);
    expect(emittedLines, isEmpty);
  });

  testWidgets('loading renders the supplied loading widget', (tester) async {
    await pumpValue(
      tester,
      const AsyncValue<int>.loading(),
      loading: () => const Text('custom loading'),
    );

    expect(find.text('custom loading'), findsOneWidget);
    expect(emittedLines, isEmpty);
  });

  testWidgets('visible error renders an affordance and logs exactly once', (
    tester,
  ) async {
    final error = StateError('visible failure');
    final value = AsyncValue<int>.error(error, StackTrace.current);

    await pumpValue(tester, value);
    await pumpValue(tester, value);

    expect(find.text("Couldn't load this section"), findsOneWidget);
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('event=ui.render_section.degraded'),
        contains('errorType=StateError'),
        contains('errorCode=async_read_failed'),
      ),
    );
  });

  test('escape-hatch reasons must be snake case identifiers', () {
    final value = AsyncValue<int>.error(StateError('x'), StackTrace.current);
    Widget build({String? invisibleBecause, String? degradedBecause}) =>
        value.view(
          data: (number) => Text('$number'),
          event: LogEvents.uiSectionUnavailable,
          invisibleBecause: invisibleBecause,
          degradedInstead: degradedBecause == null
              ? null
              : () => const SizedBox(),
          degradedBecause: degradedBecause,
        );

    expect(
      () => build(invisibleBecause: 'a prose reason'),
      throwsAssertionError,
    );
    expect(
      () => build(degradedBecause: 'Readable; live status withheld.'),
      throwsAssertionError,
    );
    expect(build(invisibleBecause: 'badge_reports_its_own_failure'), isNotNull);
  });

  testWidgets('invisible error shrinks but logs its written reason', (
    tester,
  ) async {
    await pumpValue(
      tester,
      AsyncValue<int>.error(StateError('hidden failure'), StackTrace.current),
      invisibleBecause: 'some_reason',
    );

    final zeroSized = find.descendant(
      of: find.byKey(subjectKey),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is SizedBox && widget.width == 0 && widget.height == 0,
      ),
    );
    expect(zeroSized, findsOneWidget);
    expect(find.text("Couldn't load this section"), findsNothing);
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('event=ui.render_section.degraded'),
        contains('invisibleBecause=some_reason'),
      ),
    );
  });

  testWidgets('retry control invokes the callback', (tester) async {
    var retryCount = 0;
    await pumpValue(
      tester,
      AsyncValue<int>.error(
        StateError('retryable failure'),
        StackTrace.current,
      ),
      onRetry: () => retryCount++,
    );

    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pump();

    expect(retryCount, 1);
  });

  testWidgets('inline and panel styles fit a small viewport', (tester) async {
    await tester.binding.setSurfaceSize(const Size(240, 220));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    for (final style in AsyncErrorStyle.values) {
      await pumpValue(
        tester,
        AsyncValue<int>.error(
          StateError('${style.name} failure'),
          StackTrace.current,
        ),
        style: style,
        onRetry: () {},
        subtreeKey: ValueKey(style),
      );
      await tester.pump();

      expect(
        tester.takeException(),
        isNull,
        reason: '${style.name} should render without overflow',
      );
      expect(find.text("Couldn't load this section"), findsOneWidget);
    }
  });

  testWidgets('panel error is vertically centered in a tall pane', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await pumpValue(
      tester,
      AsyncValue<int>.error(StateError('pane failure'), StackTrace.current),
      style: AsyncErrorStyle.panel,
    );
    final rect = tester.getRect(find.byType(OpenRailEmptyState));
    expect((rect.center.dy - 400).abs(), lessThanOrEqualTo(2));
  });

  testWidgets('structured fields are emitted alongside the event id', (
    tester,
  ) async {
    await pumpValue(
      tester,
      AsyncValue<int>.error(StateError('field failure'), StackTrace.current),
      fields: {'section': LogValue.token('chat_citations')},
    );

    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('event=ui.render_section.degraded'),
        contains('section=chat_citations'),
      ),
    );
  });

  testWidgets('degraded substitute renders and logs exactly once', (
    tester,
  ) async {
    final error = StateError('degraded failure');
    final value = AsyncValue<int>.error(error, StackTrace.current);

    await pumpValue(
      tester,
      value,
      degradedInstead: () => const Text('degraded substitute'),
      degradedBecause: 'navigation_target_must_remain',
    );
    await pumpValue(
      tester,
      value,
      degradedInstead: () => const Text('degraded substitute'),
      degradedBecause: 'navigation_target_must_remain',
    );

    expect(find.text('degraded substitute'), findsOneWidget);
    expect(find.text("Couldn't load this section"), findsNothing);
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      contains('degradedBecause=navigation_target_must_remain'),
    );
  });

  testWidgets('caller fields cannot overwrite invisible reason', (
    tester,
  ) async {
    await pumpValue(
      tester,
      AsyncValue<int>.error(StateError('hidden failure'), StackTrace.current),
      fields: {'invisibleBecause': LogValue.token('caller_supplied_override')},
      invisibleBecause: 'primitive_owned_reason',
    );

    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('invisibleBecause=primitive_owned_reason'),
        isNot(contains('invisibleBecause=caller_supplied_override')),
      ),
    );
  });
}
