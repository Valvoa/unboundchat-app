// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/widgets/logged_detail.dart';

void main() {
  const subjectKey = ValueKey('logged-detail-subject');
  late List<String> emittedLines;

  setUp(() {
    emittedLines = [];
    AppLogger.instance.installSessionSink(emittedLines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  Future<void> pumpDetail(
    WidgetTester tester, {
    required String detail,
    required LogEvent event,
    required String childLabel,
    String? sourceFailureRef,
  }) {
    return tester.pumpWidget(
      MaterialApp(
        home: KeyedSubtree(
          key: subjectKey,
          child: LoggedDetail(
            detail: detail,
            sourceFailureRef: sourceFailureRef,
            event: event,
            child: Text(childLabel),
          ),
        ),
      ),
    );
  }

  testWidgets('observing a saved sync failure is safe and survives remount', (
    tester,
  ) async {
    for (var i = 0; i < 2; i++) {
      await pumpDetail(
        tester,
        detail: 'PRIVATE_URL_AND_TEXT',
        event: LogEvents.syncHeaderStatusReportedObserved,
        childLabel: 'status',
      );
      await tester.pumpWidget(const SizedBox());
    }
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      contains('event=sync.header_status_reported.observed'),
    );
    expect(emittedLines.single, contains('sourceFailureRef='));
    expect(emittedLines.single, contains('reason=existing_sync_error'));
    expect(emittedLines.single, isNot(contains('PRIVATE')));
  });

  testWidgets('new failures with the same code have distinct observations', (
    tester,
  ) async {
    for (final ref in [
      'd45e59a88b',
      'd45e59a88b',
      'bd37a9c4e1',
      'd45e59a88b',
    ]) {
      await pumpDetail(
        tester,
        detail: 'full_sync_failed',
        event: LogEvents.syncHeaderStatusReportedObserved,
        childLabel: 'status',
        sourceFailureRef: ref,
      );
      await tester.pumpWidget(const SizedBox());
    }
    expect(emittedLines, hasLength(2));
    expect(emittedLines.first, contains('sourceFailureRef=d45e59a88b'));
    expect(emittedLines.last, contains('sourceFailureRef=bd37a9c4e1'));
    expect(emittedLines.every((line) => !line.contains('Error:')), isTrue);
  });

  testWidgets(
    'logs once for the same detail and again when detail or event changes',
    (tester) async {
      await pumpDetail(
        tester,
        detail: 'first detail',
        event: LogEvents.syncSidebarStatusReportedFailed,
        childLabel: 'first child',
      );

      expect(find.text('first child'), findsOneWidget);
      expect(emittedLines, hasLength(1));
      expect(
        emittedLines.single,
        contains('event=sync.sidebar_status_reported.observed'),
      );

      await pumpDetail(
        tester,
        detail: 'first detail',
        event: LogEvents.syncSidebarStatusReportedFailed,
        childLabel: 'updated child',
      );

      expect(find.text('updated child'), findsOneWidget);
      expect(emittedLines, hasLength(1));

      await pumpDetail(
        tester,
        detail: 'second detail',
        event: LogEvents.syncSidebarStatusReportedFailed,
        childLabel: 'updated child',
      );

      expect(emittedLines, hasLength(2));

      await pumpDetail(
        tester,
        detail: 'second detail',
        event: LogEvents.syncFooterStatusReportedObserved,
        childLabel: 'updated child',
      );

      expect(emittedLines, hasLength(3));
      expect(
        emittedLines.last,
        contains('event=sync.footer_status_reported.observed'),
      );
    },
  );

  testWidgets('never exports the displayed technical detail', (tester) async {
    await pumpDetail(
      tester,
      detail: 'type=StateError category=constraint',
      event: LogEvents.syncHeaderStatusReportedObserved,
      childLabel: 'status child',
    );

    expect(
      emittedLines.single,
      isNot(contains('type=StateError category=constraint')),
    );
  });

  testWidgets('does not attach the widget build stack to a status record', (
    tester,
  ) async {
    await pumpDetail(
      tester,
      detail: 'full_sync_failed',
      event: LogEvents.syncHeaderStatusReportedObserved,
      childLabel: 'status child',
    );

    expect(emittedLines.single, isNot(contains('Stack:')));
  });
}
