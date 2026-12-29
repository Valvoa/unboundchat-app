// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/providers/agent_browser_controls_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_live_state.dart';
import 'package:unboundchat/features/agent/presentation/widgets/browser_live/agent_browser_live_viewport.dart';

import '../../helpers/service_failure_logs.dart';
import '../../helpers/test_app.dart';
import 'agent_browser_test_fakes.dart';

void main() {
  setUp(initTestPreferences);

  for (final change in [
    'handback',
    'retake',
    'session',
    'session ABA',
    'dispose',
  ]) {
    testWidgets('queued input loses authority on $change', (tester) async {
      final logs = captureServiceFailureLogs();
      final controls = _BlockedControls();
      Future<void> pump({bool control = true, String session = 'one'}) =>
          _pump(tester, controls, control: control, session: session);
      await pump();
      final input = find.byKey(AgentBrowserLiveViewportKeys.frameInput);
      final point = tester.getCenter(input);
      await tester.tapAt(point);
      await tester.pump();
      expect(controls.taps, hasLength(1));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.tapAt(point);
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(point));
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 60)));
      if (change == 'dispose') {
        await tester.pumpWidget(const SizedBox());
      } else if (change.startsWith('session')) {
        await pump(session: 'two');
        if (change == 'session ABA') await pump();
      } else {
        await pump(control: false);
        if (change == 'retake') await pump();
      }
      expect(
        logs,
        contains(
          allOf(
            contains('event=agent.browser_native_call.cancelled'),
            contains(
              change == 'dispose'
                  ? 'reason=disposed'
                  : 'reason=control_changed',
            ),
            contains('recordCount=4'),
          ),
        ),
      );
      controls.block.complete();
      await tester.pump();
      expect(controls.taps, hasLength(1));
      expect(controls.keys, isEmpty);
      expect(controls.typed, isEmpty);
      expect(controls.scrolls, isEmpty);
      if (change != 'dispose' && change != 'handback') {
        await tester.tap(find.byKey(AgentBrowserLiveViewportKeys.frameInput));
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await tester.sendEventToBinding(pointer.hover(point));
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, 10)));
        await tester.pump();
        expect(controls.taps, hasLength(2));
        expect(controls.typed, ['b']);
        expect(controls.scrolls, hasLength(1));
        expect(
          controls.scrolls.single.dy,
          closeTo(10 * 1280 / tester.getSize(input).width, 0.01),
        );
      }
    });
  }

  testWidgets('slow input retains at most 32 pending operations in order', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final controls = _BlockedControls();
    await _pump(tester, controls);
    await tester.tap(find.byKey(AgentBrowserLiveViewportKeys.frameInput));
    await tester.pump();
    for (var i = 0; i < 100; i++) {
      await tester.sendKeyEvent(
        i.isEven ? LogicalKeyboardKey.enter : LogicalKeyboardKey.backspace,
      );
    }
    controls.block.complete();
    await tester.pump();
    expect(controls.keys, [
      for (var i = 0; i < 32; i++) i.isEven ? 'Enter' : 'Backspace',
    ]);
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.browser_native_call.cancelled'),
          contains('reason=queue_full'),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(controls.keys.last, 'Tab');
  });

  testWidgets('retake admits fresh input while the old dispatch settles', (
    tester,
  ) async {
    final controls = _BlockedControls();
    await _pump(tester, controls);
    await tester.tap(find.byKey(AgentBrowserLiveViewportKeys.frameInput));
    await tester.pump();
    for (var i = 0; i < 32; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    }
    await _pump(tester, controls, control: false);
    await _pump(tester, controls);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    expect(controls.typed, isEmpty, reason: 'never overlap dispatched input');
    controls.block.complete();
    await tester.pump();
    expect(controls.keys, isEmpty);
    expect(controls.typed, ['b']);
  });

  testWidgets('a rejected scroll does not leak into later scrolling', (
    tester,
  ) async {
    final controls = _BlockedControls();
    await _pump(tester, controls);
    final input = find.byKey(AgentBrowserLiveViewportKeys.frameInput);
    final point = tester.getCenter(input);
    await tester.tapAt(point);
    await tester.pump();
    for (var i = 0; i < 32; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    }
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(point));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 60)));
    controls.block.complete();
    await tester.pump();
    expect(controls.scrolls, isEmpty);
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 10)));
    await tester.pump();
    expect(controls.scrolls, hasLength(1));
    expect(
      controls.scrolls.single.dy,
      closeTo(10 * 1280 / tester.getSize(input).width, 0.01),
    );
  });

  testWidgets('scroll bursts coalesce behind a slow operation', (tester) async {
    final controls = _BlockedControls();
    await _pump(tester, controls);
    final input = find.byKey(AgentBrowserLiveViewportKeys.frameInput);
    final point = tester.getCenter(input);
    await tester.tapAt(point);
    await tester.pump();
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(point));
    for (var i = 0; i < 100; i++) {
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 2)));
    }
    controls.block.complete();
    await tester.pump();
    expect(controls.scrolls, hasLength(1));
    expect(
      controls.scrolls.single.dy,
      closeTo(200 * 1280 / tester.getSize(input).width, 0.01),
    );
  });
}

Future<void> _pump(
  WidgetTester tester,
  _BlockedControls controls, {
  bool control = true,
  String session = 'one',
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: controls.overrides,
      child: Scaffold(
        body: AgentBrowserLiveViewport(
          live: AgentBrowserLiveState(sessionId: session, runId: 41),
          inControl: control,
        ),
      ),
    ),
  );
  await tester.pump();
}

class _BlockedControls extends FakeAgentBrowserControls {
  _BlockedControls() : super(surface: AgentBrowserLiveSurface.frameStream);

  final block = Completer<void>();

  @override
  Future<void> tap(String sessionId, Offset pagePoint) async {
    await super.tap(sessionId, pagePoint);
    await block.future;
  }
}
