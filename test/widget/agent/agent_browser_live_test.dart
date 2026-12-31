// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/data/providers/agent_engagement_provider.dart';
import 'dart:ui' show Tristate;
import 'dart:async';
import 'dart:convert';

import 'package:flutter/semantics.dart';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_browser_controls_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_live_state.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_recovery.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/presentation/widgets/browser_live/agent_browser_live_viewport.dart';
import 'package:unboundchat/features/agent/presentation/widgets/browser_live/agent_browser_live_panel.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_agent_run_card.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart'
    show AgentRunProjectFileRevision;

import '../../helpers/test_app.dart';
import '../../helpers/service_failure_logs.dart';
import 'agent_browser_test_fakes.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  Future<void> pumpCard(
    WidgetTester tester, {
    required FakeAgentBrowserControls controls,
    required AgentRunTimelineState state,
    _FakeLifecycle? lifecycle,
    void Function(String)? recordFeature,
  }) async {
    tester.view.physicalSize = const Size(412, 892) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ..._runOverrides(state, lifecycle ?? _FakeLifecycle()),
          ...controls.overrides,
          if (recordFeature != null)
            agentEngagementProvider.overrideWithValue(recordFeature),
        ],
        child: const Scaffold(
          body: SingleChildScrollView(
            child: ChatAgentRunCard(runSyncId: 'run-live'),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> openPanel(WidgetTester tester) async {
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveTile)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLivePanel)),
      findsOneWidget,
    );
  }

  testWidgets('opening browser panel records content-free interest', (
    tester,
  ) async {
    final features = <String>[];
    await pumpCard(
      tester,
      controls: FakeAgentBrowserControls(initial: sampleLiveState()),
      state: _timeline(AgentRunFeatureStatus.running),
      recordFeature: features.add,
    );
    await openPanel(tester);
    expect(features, ['browser_takeover_opened']);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets(
    'landscape takeover keeps the page and address usable above the keyboard',
    (tester) async {
      await pumpCard(
        tester,
        controls: FakeAgentBrowserControls(
          initial: sampleLiveState(inTakeover: true),
          view: const SizedBox.expand(),
        ),
        state: _timeline(AgentRunFeatureStatus.running),
      );
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(844, 390);
      await tester.pump();
      await openPanel(tester);
      final field = find.byKey(
        const ValueKey(ScenarioKeys.agentBrowserLiveAddressField),
      );
      await tester.tap(field);
      tester.view.viewInsets = const FakeViewPadding(bottom: 200);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
      final page = tester.getRect(
        find.byKey(AgentBrowserLiveViewportKeys.page),
      );
      expect(
        page.intersect(const Rect.fromLTWH(0, 0, 844, 190)).height,
        greaterThan(0),
      );
      expect(field.hitTestable(), findsOneWidget);
      await tester.enterText(field, 'example.org');
      expect(tester.widget<TextField>(field).controller!.text, 'example.org');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets('the whole panel stays above a tablet keyboard', (tester) async {
    await pumpCard(
      tester,
      controls: FakeAgentBrowserControls(
        initial: sampleLiveState(inTakeover: true),
      ),
      state: _timeline(AgentRunFeatureStatus.running),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pump();
    await openPanel(tester);
    final panel = find.byKey(
      const ValueKey(ScenarioKeys.agentBrowserLivePanel),
    );
    expect(tester.getSize(panel).height, 720);

    tester.view.viewInsets = const FakeViewPadding(bottom: 350);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final rect = tester.getRect(panel);
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(rect.bottom, lessThanOrEqualTo(450));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('takeover panel presents the pending native page dialog', (
    tester,
  ) async {
    final controls = FakeAgentBrowserControls(
      initial: sampleLiveState(inTakeover: true).copyWith(
        pendingDialog: const AgentBrowserDialog(
          sessionId: 'browser-session-1',
          tabId: 'tab-1',
          pageId: 'page-1',
          id: 'dialog-1',
          type: 'confirm',
          message: 'Page asks for confirmation',
          origin: 'https://example.com',
        ),
      ),
    );
    await pumpCard(
      tester,
      controls: controls,
      state: _timeline(AgentRunFeatureStatus.running),
    );
    await openPanel(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('This page asks you to confirm'), findsOneWidget);
    expect(find.text('Page asks for confirmation'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(controls.dialogAnswers.single.$1.id, 'dialog-1');
    expect(controls.dialogAnswers.single.$2, false);
  });

  testWidgets('live tile is hidden without a browser session', (tester) async {
    final semantics = tester.ensureSemantics();
    final controls = FakeAgentBrowserControls();
    await pumpCard(
      tester,
      controls: controls,
      state: _timeline(AgentRunFeatureStatus.running),
    );
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveTile)),
      findsNothing,
    );

    controls.publish(sampleLiveState());
    await tester.pump();
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveTile)),
      findsOneWidget,
    );
    expect(find.text('northwind-outfitters.com'), findsOneWidget);
    expect(find.text('Live'), findsOneWidget);
    expect(
      tester
          .getSemantics(
            find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveTile)),
          )
          .label,
      'Agent browser on northwind-outfitters.com. Open the live view.',
    );

    controls.publish(null);
    await tester.pump();
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveTile)),
      findsNothing,
    );
    semantics.dispose();
  });

  testWidgets('browser semantics activate tile, navigation and Close', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      final controls = FakeAgentBrowserControls(
        initial: sampleLiveState(inTakeover: true),
        view: const FakeLivePage(),
      );
      await pumpCard(
        tester,
        controls: controls,
        state: _timeline(AgentRunFeatureStatus.running),
      );
      Future<void> activate(String key) async {
        final node = tester.getSemantics(find.byKey(ValueKey(key)));
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        node.owner!.performAction(node.id, SemanticsAction.tap);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }

      await activate(ScenarioKeys.agentBrowserLiveTile);
      await activate(ScenarioKeys.agentBrowserLiveReloadButton);
      await activate(ScenarioKeys.agentBrowserLiveBackButton);
      final forward = tester
          .getSemantics(
            find.byKey(
              const ValueKey(ScenarioKeys.agentBrowserLiveForwardButton),
            ),
          )
          .getSemanticsData();
      expect(forward.hasAction(SemanticsAction.tap), isFalse);
      expect(forward.flagsCollection.isEnabled == Tristate.isTrue, isFalse);
      expect(controls.navigations, [
        (AgentBrowserUserNavigation.reload, null),
        (AgentBrowserUserNavigation.back, null),
      ]);
      await activate(ScenarioKeys.agentBrowserLiveCloseButton);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentBrowserLivePanel)),
        findsNothing,
      );
    } finally {
      handle.dispose();
    }
  });

  testWidgets(
    'terminal takeover still offers Give back without starting another',
    (tester) async {
      final controls = FakeAgentBrowserControls(
        initial: sampleLiveState(inTakeover: true),
        view: const FakeLivePage(),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._runOverrides(
              _timeline(AgentRunFeatureStatus.completed),
              _FakeLifecycle(),
            ),
            ...controls.overrides,
          ],
          child: const Scaffold(
            body: AgentBrowserLivePanel(runSyncId: 'run-live', runId: 41),
          ),
        ),
      );
      await tester.pump();
      final giveBack = find.byKey(
        const ValueKey(ScenarioKeys.agentBrowserLiveGiveBackButton),
      );
      expect(giveBack, findsOneWidget);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveStopButton)),
        findsNothing,
      );
      await tester.tap(giveBack);
      await tester.pump();
      expect(controls.calls, ['giveBack:browser-session-1']);
      expect(
        find.byKey(
          const ValueKey(ScenarioKeys.agentBrowserLiveTakeControlButton),
        ),
        findsNothing,
      );
    },
  );

  testWidgets('a transient preview error does not end the open live view', (
    tester,
  ) async {
    // Phone check 1.5.157 (N18): a stream error read as "no session" and the
    // panel said the session had ended while the run kept browsing.
    final controls = FakeAgentBrowserControls(
      initial: sampleLiveState(),
      view: const FakeLivePage(),
    );
    await pumpCard(
      tester,
      controls: controls,
      state: _timeline(AgentRunFeatureStatus.running),
    );
    await openPanel(tester);
    expect(find.byKey(const ValueKey('fake-live-page')), findsOneWidget);

    controls.publishError(StateError('preview capture failed'));
    await tester.pump();
    expect(find.text('This browser session has ended.'), findsNothing);
    expect(find.byKey(const ValueKey('fake-live-page')), findsOneWidget);
    expect(controls.buildLiveViewCount, 1, reason: 'same native view');

    // A closed session still ends the view.
    controls.publish(null);
    await tester.pump();
    expect(find.text('This browser session has ended.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets(
    'panel blocks page input while the agent drives, then hands control over and back',
    (tester) async {
      var pageTaps = 0;
      final controls = FakeAgentBrowserControls(
        initial: sampleLiveState(),
        view: FakeLivePage(onTap: () => pageTaps++),
      );
      await pumpCard(
        tester,
        controls: controls,
        state: _timeline(AgentRunFeatureStatus.running),
      );
      await openPanel(tester);

      expect(controls.buildLiveViewCount, 1);
      expect(
        find.byKey(AgentBrowserLiveViewportKeys.agentDrivingOverlay),
        findsOneWidget,
      );
      expect(
        find.text('Agent is browsing — Take control to use the page'),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('fake-live-page')),
        warnIfMissed: false,
      );
      expect(pageTaps, 0, reason: 'the veil must absorb input');

      await tester.tap(
        find.byKey(
          const ValueKey(ScenarioKeys.agentBrowserLiveTakeControlButton),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(controls.calls, ['takeControl:browser-session-1']);
      expect(
        find.text(
          "You're in control. The agent will continue when you give back.",
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(AgentBrowserLiveViewportKeys.agentDrivingOverlay),
        findsNothing,
      );
      expect(controls.buildLiveViewCount, 1, reason: 'the view is built once');

      await tester.tap(find.byKey(const ValueKey('fake-live-page')));
      expect(pageTaps, 1);

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveGiveBackButton)),
      );
      await tester.pump();
      await tester.pump();
      expect(controls.calls.last, 'giveBack:browser-session-1');
      expect(
        find.byKey(AgentBrowserLiveViewportKeys.agentDrivingOverlay),
        findsOneWidget,
      );
    },
  );

  testWidgets('navigation controls and the address bar work only in control', (
    tester,
  ) async {
    final controls = FakeAgentBrowserControls(
      initial: sampleLiveState(),
      view: const FakeLivePage(),
    );
    await pumpCard(
      tester,
      controls: controls,
      state: _timeline(AgentRunFeatureStatus.running),
    );
    await openPanel(tester);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveReloadButton)),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveAddressField)),
      findsNothing,
    );

    controls.publish(sampleLiveState(inTakeover: true));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveReloadButton)),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveBackButton)),
    );
    await tester.pump();
    final field = find.byKey(
      const ValueKey(ScenarioKeys.agentBrowserLiveAddressField),
    );
    expect(
      tester.widget<TextField>(field).controller!.text,
      'https://www.northwind-outfitters.com/account/orders',
    );
    await tester.enterText(field, 'example.org/help');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    expect(controls.navigations, [
      (AgentBrowserUserNavigation.reload, null),
      (AgentBrowserUserNavigation.back, null),
      (AgentBrowserUserNavigation.open, 'example.org/help'),
    ]);
  });

  testWidgets('Stop in the panel uses the run Stop confirmation', (
    tester,
  ) async {
    final lifecycle = _FakeLifecycle();
    final controls = FakeAgentBrowserControls(
      initial: sampleLiveState(),
      view: const FakeLivePage(),
    );
    await pumpCard(
      tester,
      controls: controls,
      state: _timeline(AgentRunFeatureStatus.running),
      lifecycle: lifecycle,
    );
    await openPanel(tester);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveStopButton)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentRunStopConfirmDialog)),
      findsOneWidget,
    );
    await tester.tap(find.text('End run'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(lifecycle.cancelled, ['run-live']);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserLivePanel)),
      findsNothing,
    );
  });

  testWidgets(
    'sign-in recovery opens the panel in takeover and I am done resumes the run',
    (tester) async {
      final lifecycle = _FakeLifecycle();
      final controls = FakeAgentBrowserControls(
        initial: sampleLiveState(),
        view: const FakeLivePage(),
      );
      await pumpCard(
        tester,
        controls: controls,
        state: _timeline(
          AgentRunFeatureStatus.browserRecoveryNeeded,
          recovery: _loginRecovery(),
        ),
        lifecycle: lifecycle,
      );
      expect(find.text('Sign in to continue'), findsOneWidget);
      final open = find.byKey(
        const ValueKey(
          '${ScenarioKeys.agentBrowserRecoveryOpenBrowserButtonPrefix}.login-1',
        ),
      );
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      // The recovery was not yet in takeover: opening the panel requests it.
      expect(controls.calls, ['takeControl:browser-session-1']);
      expect(find.text('Sign in to continue'), findsWidgets);
      expect(
        find.text(
          "You're in control. The agent will continue when you give back.",
        ),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveGiveBackButton)),
      );
      await tester.pump();
      expect(lifecycle.feedbackRunSyncId, 'run-live');
      expect(lifecycle.feedback, contains('login'));
      expect(
        controls.calls.where((call) => call.startsWith('giveBack')),
        isEmpty,
        reason: 'the run resumes and ends takeover itself',
      );
    },
  );

  testWidgets('recovery without a live browser offers only I am done', (
    tester,
  ) async {
    final lifecycle = _FakeLifecycle();
    await pumpCard(
      tester,
      controls: FakeAgentBrowserControls(),
      state: _timeline(
        AgentRunFeatureStatus.browserRecoveryNeeded,
        recovery: _loginRecovery(),
      ),
      lifecycle: lifecycle,
    );
    expect(
      find.byKey(
        const ValueKey(
          '${ScenarioKeys.agentBrowserRecoveryOpenBrowserButtonPrefix}.login-1',
        ),
      ),
      findsNothing,
    );
    final done = find.byKey(
      const ValueKey(
        '${ScenarioKeys.agentBrowserRecoveryCompleteButtonPrefix}.login-1',
      ),
    );
    expect(find.text("I'm done"), findsOneWidget);
    // Let the attention reveal finish before scrolling to the recovery
    // action; its larger accessible target can put the card beyond the view.
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(done);
    await tester.pump();
    await tester.tap(done);
    await tester.pump();
    expect(lifecycle.feedback, contains('login'));
  });

  testWidgets('tile Give back hands a manual takeover back to the agent', (
    tester,
  ) async {
    final controls = FakeAgentBrowserControls(
      initial: sampleLiveState(inTakeover: true),
    );
    await pumpCard(
      tester,
      controls: controls,
      state: _timeline(AgentRunFeatureStatus.running),
    );
    expect(find.text("You're in control"), findsOneWidget);
    await tester.tap(
      find.byKey(
        const ValueKey(ScenarioKeys.agentBrowserLiveTileGiveBackButton),
      ),
    );
    await tester.pump();
    expect(controls.calls, ['giveBack:browser-session-1']);
  });

  group('recovery Give back', () {
    const actionFailed = "That didn't work in the browser. Try again.";
    final panelGiveBack = find.byKey(
      const ValueKey(ScenarioKeys.agentBrowserLiveGiveBackButton),
    );
    final tileGiveBack = find.byKey(
      const ValueKey(ScenarioKeys.agentBrowserLiveTileGiveBackButton),
    );

    Iterable<String> controlFailures(List<String> logs) => logs.where(
      (line) => line.contains('event=agent.browser_live_control.failed '),
    );

    Future<void> pumpRecoveryInControl(
      WidgetTester tester,
      _FakeLifecycle lifecycle,
    ) => pumpCard(
      tester,
      controls: FakeAgentBrowserControls(
        initial: sampleLiveState(inTakeover: true),
      ),
      state: _timeline(
        AgentRunFeatureStatus.browserRecoveryNeeded,
        recovery: _loginRecovery(),
      ),
      lifecycle: lifecycle,
    );

    Future<void> openRecoveryPanel(WidgetTester tester) async {
      final open = find.byKey(
        const ValueKey(
          '${ScenarioKeys.agentBrowserRecoveryOpenBrowserButtonPrefix}.login-1',
        ),
      );
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(panelGiveBack, findsOneWidget);
    }

    testWidgets('a repeated panel tap while the run resumes is not an error', (
      tester,
    ) async {
      final lifecycle = _FakeLifecycle();
      await pumpRecoveryInControl(tester, lifecycle);
      await openRecoveryPanel(tester);
      final logs = captureServiceFailureLogs();

      await tester.tap(panelGiveBack);
      await tester.pump();
      expect(lifecycle.submitCount, 1);
      await tester.tap(panelGiveBack, warnIfMissed: false);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(lifecycle.submitCount, 1);
      expect(tester.widget<FilledButton>(panelGiveBack).onPressed, isNull);
      expect(controlFailures(logs), isEmpty, reason: logs.join('\n'));
      expect(find.text(actionFailed), findsNothing);
    });

    testWidgets('a pause another surface already answered returns quietly', (
      tester,
    ) async {
      final lifecycle = _FakeLifecycle(
        firstSubmission: AgentFeedbackSubmission.alreadySubmitted,
      );
      await pumpRecoveryInControl(tester, lifecycle);
      await openRecoveryPanel(tester);
      final logs = captureServiceFailureLogs();

      await tester.tap(panelGiveBack);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(lifecycle.submitCount, 1);
      expect(tester.widget<FilledButton>(panelGiveBack).onPressed, isNull);
      expect(controlFailures(logs), isEmpty, reason: logs.join('\n'));
      expect(find.text(actionFailed), findsNothing);
    });

    testWidgets('a run that is not waiting reports its own code', (
      tester,
    ) async {
      final lifecycle = _FakeLifecycle(
        firstSubmission: AgentFeedbackSubmission.notWaiting,
      );
      await pumpRecoveryInControl(tester, lifecycle);
      await openRecoveryPanel(tester);
      final logs = captureServiceFailureLogs();

      await tester.tap(panelGiveBack);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      final failure = controlFailures(logs).single;
      expect(failure, contains('errorCode=agent_browser_recovery_not_waiting'));
      expect(find.text(actionFailed), findsOneWidget);
      // Nothing resumed, so the user can try again once the pause is armed.
      expect(tester.widget<FilledButton>(panelGiveBack).onPressed, isNotNull);
    });

    testWidgets('a repeated tile tap while the run resumes is not an error', (
      tester,
    ) async {
      final lifecycle = _FakeLifecycle();
      await pumpRecoveryInControl(tester, lifecycle);
      // Let the attention reveal finish so the tile is where it rests.
      await tester.pump(const Duration(milliseconds: 400));
      await tester.ensureVisible(tileGiveBack);
      await tester.pump();
      final logs = captureServiceFailureLogs();

      await tester.tap(tileGiveBack);
      await tester.pump();
      expect(lifecycle.submitCount, 1);
      await tester.tap(tileGiveBack, warnIfMissed: false);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(lifecycle.submitCount, 1);
      expect(tester.widget<TextButton>(tileGiveBack).onPressed, isNull);
      expect(controlFailures(logs), isEmpty, reason: logs.join('\n'));
      expect(find.text(actionFailed), findsNothing);
    });
  });

  group('Linux frame stream', () {
    Future<FakeAgentBrowserControls> pumpFramePanel(
      WidgetTester tester, {
      required bool inTakeover,
    }) async {
      final controls = FakeAgentBrowserControls(
        initial: sampleLiveState(
          inTakeover: inTakeover,
          thumbnail: samplePageThumbnail(),
        ),
        surface: AgentBrowserLiveSurface.frameStream,
      );
      await pumpCard(
        tester,
        controls: controls,
        state: _timeline(AgentRunFeatureStatus.running),
      );
      await openPanel(tester);
      return controls;
    }

    testWidgets('forwards taps, scrolls and keys in page coordinates', (
      tester,
    ) async {
      final controls = await pumpFramePanel(tester, inTakeover: true);
      final input = find.byKey(AgentBrowserLiveViewportKeys.frameInput);
      expect(input, findsOneWidget);
      final box = tester.getRect(input);

      await tester.tapAt(box.center);
      await tester.pump();
      expect(controls.taps, hasLength(1));
      expect(controls.taps.single.dx, closeTo(640, 1));
      expect(controls.taps.single.dy, closeTo(450, 1));

      await tester.tapAt(box.topLeft + Offset(box.width / 4, box.height / 10));
      await tester.pump();
      expect(controls.taps.last.dx, closeTo(320, 1));
      expect(controls.taps.last.dy, closeTo(90, 1));

      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(box.center));
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 60)));
      await tester.pump();
      expect(controls.scrolls, hasLength(1));
      expect(controls.scrolls.single.dy, closeTo(60 * 1280 / box.width, 0.5));

      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(controls.typed, ['a']);
      expect(controls.keys, ['Enter', 'Backspace']);
    });

    testWidgets(
      'forwards modifier chords and pastes clipboard in input order',
      (tester) async {
        final controls = await pumpFramePanel(tester, inTakeover: true);
        final logs = captureServiceFailureLogs();
        final clipboard =
            '${'x' * 3999}😀synthetic-private-clipboard-${'y' * 1200}';
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.getData') return {'text': clipboard};
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(controls.keys, [
          'Shift+Tab',
          'Control+Backspace',
          'Control+a',
          'Enter',
        ]);
        expect(controls.typed.join(), clipboard);
        expect(controls.typed.every((text) => text.length <= 4000), isTrue);
        expect(controls.inputOrder, [
          'key:Shift+Tab',
          'key:Control+Backspace',
          'key:Control+a',
          'text',
          'text',
          'key:Enter',
        ]);
        expect(
          controls.typed.first.length,
          3999,
          reason: 'do not split a surrogate pair',
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.browser_native_call.started'),
              contains('operation=live_paste'),
            ),
          ),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.browser_native_call.ok'),
              contains('elapsedMs='),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('synthetic-private-clipboard')));
      },
    );

    testWidgets(
      'pending clipboard read cannot paste after handback and retake',
      (tester) async {
        final controls = await pumpFramePanel(tester, inTakeover: true);
        final clipboard = Completer<Object?>();
        var reads = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.getData') {
              reads++;
              return clipboard.future;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(reads, 1);
        controls.publish(sampleLiveState(inTakeover: false));
        await tester.pump();
        controls.publish(sampleLiveState(inTakeover: true));
        await tester.pump();
        clipboard.complete({'text': 'synthetic-private-clipboard'});
        await tester.pump();
        expect(controls.typed, isEmpty);
      },
    );

    testWidgets(
      'clipboard failure logs no clipboard contents and later input works',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final controls = await pumpFramePanel(tester, inTakeover: true);
        var reads = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.getData') {
              reads++;
              throw PlatformException(code: 'synthetic-private-clipboard');
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(reads, 1);
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.browser_live_control.failed'),
              contains('errorCode='),
              contains('errorRuntimeType='),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('synthetic-private-clipboard')));
        expect(controls.keys, ['Enter']);
      },
    );

    testWidgets(
      'clipboard timeout retires late paste without misreporting success',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final controls = await pumpFramePanel(tester, inTakeover: true);
        final clipboard = Completer<Object?>();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.getData') return clipboard.future;
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        await tester.pump(
          InteractionBudgets.longOperation + const Duration(seconds: 1),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=performance.bounded_operation.timed_out'),
              contains('operation=live_paste'),
              contains('errorCode='),
            ),
          ),
        );
        clipboard.complete({'text': 'synthetic-private-clipboard'});
        await tester.pump();
        expect(controls.typed, isEmpty);
        expect(
          logs.where(
            (line) => line.contains('event=agent.browser_native_call.ok'),
          ),
          isEmpty,
        );
        expect(logs.join(), isNot(contains('synthetic-private-clipboard')));
      },
    );

    testWidgets('forwards nothing while the agent drives', (tester) async {
      final controls = await pumpFramePanel(tester, inTakeover: false);
      expect(find.byKey(AgentBrowserLiveViewportKeys.frameInput), findsNothing);
      final page = tester.getRect(
        find.byKey(AgentBrowserLiveViewportKeys.page),
      );
      await tester.tapAt(page.center);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.pump();
      expect(controls.taps, isEmpty);
      expect(controls.typed, isEmpty);
    });
  });
}

/// A paused run: the first submit answers the pause and every repeat finds
/// it already answered, while the fake timeline keeps showing the recovery.
class _FakeLifecycle extends Fake implements AgentRunLifecycleActions {
  _FakeLifecycle({this.firstSubmission = AgentFeedbackSubmission.accepted});

  final AgentFeedbackSubmission firstSubmission;
  final cancelled = <String>[];
  String? feedbackRunSyncId;
  String? feedback;
  var submitCount = 0;

  @override
  Future<void> cancelRun(String runSyncId) async => cancelled.add(runSyncId);

  @override
  Future<bool> submitFeedback(String runSyncId, String feedback) async =>
      await submitFeedbackResult(runSyncId, feedback) ==
      AgentFeedbackSubmission.accepted;

  @override
  Future<AgentFeedbackSubmission> submitFeedbackResult(
    String runSyncId,
    String feedback,
  ) async {
    feedbackRunSyncId = runSyncId;
    this.feedback = feedback;
    return submitCount++ == 0
        ? firstSubmission
        : AgentFeedbackSubmission.alreadySubmitted;
  }
}

List<Override> _runOverrides(
  AgentRunTimelineState state,
  _FakeLifecycle lifecycle,
) {
  return [
    agentRunBySyncIdProvider.overrideWith((_, _) => Stream.value(state.run)),
    agentRunTimelineProvider.overrideWith((_, _) => Stream.value(state)),
    agentRunSourcesProvider.overrideWith(
      (_, _) => Stream.value(const <AgentRunSource>[]),
    ),
    agentRunWorkspaceFilesProvider.overrideWith(
      (_, _) => Stream.value(const <AgentWorkspaceFile>[]),
    ),
    agentRunProjectFileRevisionsProvider.overrideWith(
      (_, _) => Stream.value(const <AgentRunProjectFileRevision>[]),
    ),
    agentRunLiveTraceProvider.overrideWith(
      (_, syncId) => Stream.value(AgentRunLiveTraceSnapshot.empty(syncId)),
    ),
    agentRunLifecycleActionsProvider.overrideWithValue(lifecycle),
  ];
}

AgentRunTimelineState _timeline(
  AgentRunFeatureStatus status, {
  AgentBrowserRecovery? recovery,
}) {
  final now = DateTime(2026, 9, 27, 10);
  return AgentRunTimelineState(
    syncId: 'run-live',
    status: status,
    run: AgentRun(
      id: 41,
      title: 'Check my last order status',
      query: 'Agent request',
      runType: 'agent_orchestrator',
      status: AgentRunStatus.running,
      metadata: jsonEncode({'toolIterationsUsed': 3, 'maxToolIterations': 20}),
      createdAt: now,
      updatedAt: now,
      syncId: 'run-live',
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    ),
    steps: const [],
    browserRecovery: recovery,
  );
}

AgentBrowserRecovery _loginRecovery() => AgentBrowserRecovery.pending(
  id: 'login-1',
  reason: AgentBrowserBlockedReason.loginRequired,
  action: AgentBrowserRecoveryAction.openBrowser,
  sessionId: 'browser-session-1',
  host: 'www.northwind-outfitters.com',
  createdAt: DateTime.utc(2026, 9, 27, 10),
);
