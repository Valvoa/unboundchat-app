// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/desktop_takeover/application/deferred_desktop_viewer.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'viewer_fixture.dart';

class TrackedViewer extends Viewer {
  int opens = 0, disposals = 0;

  @override
  Future<void> open() async {
    opens++;
    await super.open();
  }

  @override
  void dispose() {
    disposals++;
    super.dispose();
  }
}

void main() {
  testWidgets(
    'creation deadline releases admission and disposes late results',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final first = Completer<DesktopViewer>();
      final second = Completer<DesktopViewer>();
      var creates = 0;
      final viewer = DeferredDesktopViewer(
        () => ++creates == 1 ? first.future : second.future,
      );
      addTearDown(viewer.dispose);
      final opening = viewer.open();
      expect(identical(opening, viewer.open()), isTrue);
      await tester.pump(const Duration(seconds: 21));
      expect(viewer.state, DesktopViewerState.unknown);
      await opening;
      expect(logs.join(), contains('agent.desktop_operation.timed_out'));
      expect(logs.join(), contains('errorType=TimeoutException'));
      expect(logs.join(), contains('errorCode=desktop_operation_timed_out'));
      expect(logs.join(), isNot(contains('agent.desktop_operation.failed')));
      final retry = viewer.open();
      expect(creates, 2);
      final stale = TrackedViewer();
      first.complete(stale);
      await tester.pump();
      expect(stale.disposals, 1);
      expect(stale.opens, 0);
      expect(identical(retry, viewer.open()), isTrue);
      final fresh = TrackedViewer();
      second.complete(fresh);
      await retry;
      expect(viewer.state, DesktopViewerState.watch);
      expect(fresh.opens, 1);
    },
  );

  for (final retirement in ['pause', 'lock', 'close', 'dispose']) {
    testWidgets(
      '$retirement cancels creation without blocking a fresh attempt',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final first = Completer<DesktopViewer>();
        final second = Completer<DesktopViewer>();
        var creates = 0;
        final viewer = DeferredDesktopViewer(
          () => ++creates == 1 ? first.future : second.future,
        );
        if (retirement != 'dispose') addTearDown(viewer.dispose);
        var finished = false;
        final opening = viewer.open().then((_) => finished = true);
        if (retirement == 'dispose') {
          viewer.dispose();
        } else if (retirement == 'close') {
          viewer.close();
        } else {
          viewer.suspend(locked: retirement == 'lock');
        }
        final retry = retirement == 'dispose' ? null : viewer.open();
        await tester.pump();
        expect(finished, isTrue);
        await opening;
        expect(
          logs.join(),
          contains('performance.bounded_operation.cancelled'),
        );
        expect(logs.join(), contains('errorCode=async_operation_cancelled'));
        if (retirement != 'dispose') {
          expect(creates, 2);
          first.completeError(StateError('private_late_failure'));
          await tester.pump();
          expect(logs.join(), contains('agent.desktop_operation.failed'));
          expect(logs.join(), isNot(contains('private_late_failure')));
          expect(identical(retry, viewer.open()), isTrue);
          second.complete(TrackedViewer());
          await retry;
          expect(viewer.state, DesktopViewerState.watch);
        } else {
          final stale = TrackedViewer();
          first.complete(stale);
          await tester.pump();
          expect(stale.disposals, 1);
          expect(stale.opens, 0);
        }
      },
    );
  }

  test(
    'asynchronous factory failure has a logged, visible failed state',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final viewer = DeferredDesktopViewer(() async {
        throw StateError('private_factory_detail');
      });
      addTearDown(viewer.dispose);
      await viewer.open();
      expect(viewer.state, DesktopViewerState.failed);
      expect(logs.join(), contains('agent.desktop_operation.started'));
      expect(logs.join(), contains('agent.desktop_operation.failed'));
      expect(logs.join(), contains('errorType=StateError'));
      expect(logs.join(), contains('errorCode=desktop_operation_failed'));
      expect(logs.join(), isNot(contains('private_factory_detail')));
    },
  );
}
