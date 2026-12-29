// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import 'runtime_activity_test_support.dart';

enum _ApprovalState { pending, approved, denied }

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final state in _ApprovalState.values) {
        testWidgets(
          'real approval ${state.name} ${brightness.name} ${formFactor.name}',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            await _pumpLegacy(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              state: state,
            );
            await expectLater(
              find.byKey(const ValueKey('approval-state-golden')),
              matchesGoldenFile(
                'goldens/approval_${state.name}_${brightness.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
  }
  testWidgets('real pending approval mirrors in RTL', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await _pumpLegacy(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      state: _ApprovalState.pending,
      rtl: true,
    );
    await expectLater(
      find.byKey(const ValueKey('approval-state-golden')),
      matchesGoldenFile('goldens/approval_pending_rtl.png'),
    );
  });
  testWidgets('runtime section shows a real approved request', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [
        ...overrides,
        ...runtimeActivityOverrides(
          rows: [
            assistantRow(1, '', calls: [call('c1', 'web_extract', {})]),
          ],
          turn: const RuntimeTurnState(
            conversationId: 7,
            active: true,
            runId: 41,
          ),
        ),
      ],
      home: Scaffold(
        body: SingleChildScrollView(
          child: RepaintBoundary(
            key: const ValueKey('runtime-approval-golden'),
            child: RuntimeActivitySection(
              state: v2Timeline(
                AgentRunStatus.running,
                pendingPermission: true,
              ),
              onOpenDetails: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.byType(AgentPermissionRequestRow), findsOneWidget);
    await tester.tap(find.text('Allow this request for this task'));
    await tester.pump();
    await expectLater(
      find.byKey(const ValueKey('runtime-approval-golden')),
      matchesGoldenFile('goldens/approval_runtime_approved_light_mobile.png'),
    );
  });
  for (final brightness in Brightness.values) {
    testWidgets('unanswered repeated email ${brightness.name}', (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      final createdAt = DateTime.utc(2026, 9, 28);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        // Riverpod pauses the preview while tickers are off.
        tickerModeEnabled: true,
        overrides: [
          agentEmailProviderDraftPreviewProvider.overrideWith(
            (_, _) => Stream.value(
              const AgentEmailProviderDraftPreview.ready(
                senderAccount: 'me@example.test',
                recipients: 'To: ann@example.test, ben@example.test',
                subject: 'Meeting notes',
                bodyPreview:
                    'Hi Ann and Ben,\n\nhere are the notes from today.\n'
                    'Please check the dates.\n\nThanks',
                attachments: 'No attachments',
              ),
            ),
          ),
        ],
        home: Scaffold(
          body: SingleChildScrollView(
            child: RepaintBoundary(
              key: const ValueKey('unanswered-email-golden'),
              child: AgentUnansweredEmailSendCard(
                runId: 41,
                draft: AgentExternalActionDraft.create(
                  id: 'repeat-1',
                  confirmationToken: 'repeat-token-1',
                  provider: 'gmail',
                  actionType: AgentExternalActionType.emailSend,
                  targetSummary: 'Gmail account 1, local email draft',
                  riskLevel: AgentExternalActionRiskLevel.critical,
                  sanitizedPayloadSummary: 'Send reviewed local email draft.',
                  createdAt: createdAt,
                  expiresAt: createdAt.add(const Duration(minutes: 10)),
                  operationBindingHash: 'c' * 64,
                  context: const {agentRepeatsUnknownEmailSendKey: true},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Subject: Meeting notes'), findsOneWidget);
      await expectLater(
        find.byKey(const ValueKey('unanswered-email-golden')),
        matchesGoldenFile(
          'goldens/unanswered_email_send_${brightness.name}_mobile.png',
        ),
      );
    });
  }
}

Future<void> _pumpLegacy(
  WidgetTester tester, {
  required Brightness brightness,
  required DesignGoldenFormFactor formFactor,
  required _ApprovalState state,
  bool rtl = false,
}) async {
  await pumpDesignGolden(
    tester,
    brightness: brightness,
    formFactor: formFactor,
    overrides: [
      agentRunPermissionActionsProvider.overrideWithValue(
        NoopPermissionActions(),
      ),
    ],
    home: Scaffold(
      body: Directionality(
        textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
        child: SingleChildScrollView(
          child: Center(
            child: SizedBox(
              width: formFactor.isDesktop ? 540 : 380,
              child: RepaintBoundary(
                key: const ValueKey('approval-state-golden'),
                child: AgentPermissionRequestRow(
                  runId: 41,
                  request: AgentPermissionRequest(
                    category: AgentPermissionCategory.urlFetch,
                    capabilityName: 'agent_fetch_url',
                    requestedAt: DateTime(2026, 9, 28),
                    scope: 'docs.example',
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  if (state != _ApprovalState.pending) {
    await tester.tap(
      find.text(
        state == _ApprovalState.approved
            ? 'Allow this request for this task'
            : 'Deny',
      ),
    );
    await tester.pump();
  }
}
