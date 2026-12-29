// SPDX-License-Identifier: MIT
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/support/domain/developer_contact.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';
import 'package:unboundchat/features/agent/domain/agent_run_post_mortem.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_post_mortem_card.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_failure_report_action.dart';

import '../../helpers/test_app.dart';
import '../../helpers/deployment_fixtures.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  testWidgets('failed run report opens Bug with diagnostics on, log text off', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: AgentRunPostMortemCard(
            postMortem: _postMortem(category: AgentFailureCategory.network),
            onRetryRequested: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l = AppLocalizations.of(
      tester.element(find.byType(AgentRunPostMortemCard)),
    )!;
    final report = find.bySemanticsLabel(l.reportProblem);
    expect(tester.getSize(report).height, greaterThanOrEqualTo(44));
    expect(tester.getSize(report).width, greaterThanOrEqualTo(44));
    expect(tester.getSemantics(report).flagsCollection.isButton, isTrue);
    final reportOutline = find.descendant(
      of: find.byType(AgentFailureReportAction),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Container &&
            widget.decoration is BoxDecoration &&
            (widget.decoration! as BoxDecoration).border != null,
      ),
    );
    final retrySurface = find.descendant(
      of: find.widgetWithText(OutlinedButton, l.retry),
      matching: find.byType(Material),
    );
    expect(
      tester.getSize(reportOutline).height,
      tester.getSize(retrySurface).height,
    );
    expect(
      tester.getCenter(reportOutline).dy,
      tester.getCenter(retrySurface).dy,
    );
    await tester.tap(report);
    await tester.pumpAndSettle();
    final sheet = tester.widget<ContactDeveloperSheet>(
      find.byType(ContactDeveloperSheet),
    );
    expect(sheet.initialReason, ContactReason.bug);
    expect(sheet.initialAttachDiagnostics, isTrue);
    expect(
      tester
          .getSemantics(find.bySemanticsLabel(l.contactReasonBug))
          .flagsCollection
          .isSelected,
      Tristate.isTrue,
    );
    // Diagnostics preset on; the log text switch below it stays off.
    final toggles = tester.widgetList<Checkbox>(find.byType(Checkbox));
    expect(toggles.map((toggle) => toggle.value), [true, false]);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  for (final interrupted in [false, true]) {
    testWidgets(
      'report hidden for ${interrupted ? 'interruption' : 'step limit'}',
      (tester) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: AgentRunPostMortemCard(
                postMortem: _postMortem(
                  category: interrupted
                      ? AgentFailureCategory.interrupted
                      : AgentFailureCategory.network,
                  actions: interrupted
                      ? const [AgentPostMortemAction.retry]
                      : const [AgentPostMortemAction.continueMoreSteps],
                ),
                onRetryRequested: () {},
                onContinueMoreSteps: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Report problem'), findsNothing);
      },
    );
  }

  for (final brightness in Brightness.values) {
    for (final locale in ['en', 'ar', 'ru']) {
      testWidgets('failed actions fit 320 at 1.3 ${brightness.name} $locale', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(320, 900);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = 1.3;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.pumpWidget(
          createTestApp(
            theme: brightness == Brightness.dark
                ? AppTheme.dark
                : AppTheme.light,
            locale: Locale(locale),
            overrides: const [],
            child: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(12),
                child: AgentRunPostMortemCard(
                  postMortem: _postMortem(
                    category: AgentFailureCategory.network,
                  ),
                  onRetryRequested: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final l = AppLocalizations.of(
          tester.element(find.byType(AgentRunPostMortemCard)),
        )!;
        expect(find.text(l.reportProblem), findsOneWidget);
        expect(find.text(l.retry), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('renders localized template parameters for every category', (
    tester,
  ) async {
    for (final category in AgentFailureCategory.values) {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: AgentRunPostMortemCard(
              postMortem: _postMortem(category: category),
            ),
          ),
        ),
      );
      await tester.pump();

      final card = find.byKey(
        const ValueKey(ScenarioKeys.agentRunPostMortemCard),
      );
      expect(card, findsOneWidget, reason: category.name);
      final parameter = switch (category) {
        AgentFailureCategory.network => 'example.com',
        AgentFailureCategory.rateLimited => 'openai/gpt-5-mini',
        _ => 'Fetch URL',
      };
      expect(
        find.descendant(of: card, matching: find.textContaining(parameter)),
        findsWidgets,
        reason: category.name,
      );
      expect(
        find.descendant(of: card, matching: find.textContaining('3 steps')),
        findsOneWidget,
      );
    }
  });

  testWidgets('expands sanitized details and fires action callbacks', (
    tester,
  ) async {
    var retried = false;
    var continued = false;
    final postMortem = _postMortem(
      category: AgentFailureCategory.network,
      actions: const [
        AgentPostMortemAction.retry,
        AgentPostMortemAction.continueMoreSteps,
      ],
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: AgentRunPostMortemCard(
            postMortem: postMortem,
            details: 'Safe summary\n#0 private stack frame',
            onRetryRequested: () => retried = true,
            onContinueMoreSteps: () => continued = true,
          ),
        ),
      ),
    );

    expect(find.text('Safe summary'), findsNothing);
    expect(
      tester
          .getSize(
            find.byKey(const ValueKey(ScenarioKeys.agentRunPostMortemDetails)),
          )
          .height,
      greaterThanOrEqualTo(44),
    );
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentRunPostMortemDetails)),
    );
    await tester.pump();
    expect(find.text('Safe summary'), findsOneWidget);
    expect(find.textContaining('private stack frame'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey('agentRunPostMortemActionPrefix.retry')),
    );
    await tester.tap(
      find.byKey(
        const ValueKey('agentRunPostMortemActionPrefix.continueMoreSteps'),
      ),
    );
    expect(retried, isTrue);
    expect(continued, isTrue);
    expect(
      tester
          .getSize(
            find.byKey(const ValueKey('agentRunPostMortemActionPrefix.retry')),
          )
          .height,
      greaterThanOrEqualTo(44),
    );
  });

  test('bounds and rejects unsafe failure details', () {
    expect(safeAgentPostMortemDetail('/home/example/private.txt'), isNull);
    expect(safeAgentPostMortemDetail('{"secret":"value"}'), isNull);
    expect(
      safeAgentPostMortemDetail(List.filled(300, 'x').join())!.length,
      lessThanOrEqualTo(240),
    );
  });

  testWidgets('omits connect-account action when connector recovery handled', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: AgentRunPostMortemCard(
            postMortem: _postMortem(
              category: AgentFailureCategory.scopeMissing,
              connectorRecoveryHandled: true,
              actions: const [],
            ),
          ),
        ),
      ),
    );

    expect(
      find.byKey(
        const ValueKey('agentRunPostMortemActionPrefix.connectAccount'),
      ),
      findsNothing,
    );
  });
}

AgentRunPostMortem _postMortem({
  required AgentFailureCategory category,
  List<AgentPostMortemAction> actions = const [AgentPostMortemAction.retry],
  bool connectorRecoveryHandled = false,
}) {
  return AgentRunPostMortem(
    category: category,
    statusReason: null,
    failingCapability: 'agent_fetch_url',
    failingHost: 'example.com',
    modelUsed: 'openai/gpt-5-mini',
    stepsCompleted: 3,
    elapsed: const Duration(seconds: 12),
    artifactsWritten: 1,
    recommendedActions: actions,
    connectorRecoveryHandled: connectorRecoveryHandled,
    toolIterationLimit: null,
  );
}
