// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';

import '../../helpers/design_golden_harness.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';

/// When OpenClaw fails an approval request, the connector closes the card
/// with its command unchanged and adds the Gateway's own denial text as one
/// plain agent row under it (connector/docs/openclaw.md, "A failed approval
/// request"). No golden is committed; set OPENCLAW_CARD_CAPTURE_ROOT to
/// write the pictures.
const _openClaw = AgentProfile(
  engine: AgentEngineKind.openclaw,
  state: AgentProfileState.ready,
  capabilities: AgentCapabilities.openclaw,
);
const _command = 'rm -rf ./build && npm run build';
const _denial =
    'Exec denied (gateway id=7c1e9b2a-5d34-4f8e-9a61-0b2d3c4e5f60, '
    'approval-request-failed): $_command';

/// A closed card that keeps its command, then the denial as an agent row.
Widget _page(GlobalKey owner, HermesMessageHistoryController history) =>
    Scaffold(
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          HermesPromptCard(
            promptLocalMessageId: 1,
            promptOwner: owner,
            prompt: HermesPrompt(
              body: _command,
              promptId: 'abcdef.12345678',
              kind: HermesPromptKind.approval,
              options: const [
                HermesPromptOption(
                  id: 'once',
                  label: 'Allow Once',
                  style: HermesPromptOptionStyle.primary,
                ),
                HermesPromptOption(
                  id: 'deny',
                  label: 'Deny',
                  style: HermesPromptOptionStyle.danger,
                ),
              ],
              state: HermesPromptState.responseWindowClosed,
              ownerEvidence: HermesPromptOwnerEvidence.matching,
              selectedOptionId: null,
            ),
            onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
              state: HermesPromptAnswerActionState.submitted,
            ),
          ),
          SizedBox(
            height: 380,
            child: HermesMessageHistory(
              controller: history,
              messages: [
                buildTestMessage(
                  id: 2,
                  conversationId: 1,
                  role: MessageRole.assistant,
                  content: _denial,
                  createdAt: DateTime(2026, 11, 21, 2, 30),
                ),
              ],
            ),
          ),
        ],
      ),
    );

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    await initTestPreferences();
  });

  for (final brightness in Brightness.values) {
    testWidgets('OpenClaw approval card ${brightness.name} with the Gateway '
        'denial row under it: closed, command kept, reason shown', (
      tester,
    ) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      final screen = GlobalKey();
      final history = HermesMessageHistoryController();
      addTearDown(history.dispose);
      final db = createTestDatabase();
      addTearDown(db.close);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        overrides: [databaseProvider.overrideWithValue(db)],
        home: RepaintBoundary(
          key: screen,
          child: AgentIdentityScope(
            profile: _openClaw,
            name: 'OpenClaw',
            child: Builder(
              builder: (context) => ColoredBox(
                // The capture has no window behind it; paint the page colour.
                color: Theme.of(context).colorScheme.surface,
                child: _page(screen, history),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(_command), findsOneWidget);
      expect(find.textContaining('approval-request-failed'), findsOneWidget);
      expect(find.text('This request is no longer available.'), findsOneWidget);
      expect(find.textContaining('OpenClaw needs your approval'), findsWidgets);
      expect(find.textContaining('Hermes'), findsNothing);
      // The agent chat's action row has Copy and no Report.
      expect(find.byType(HermesMessageActions), findsOneWidget);
      final l10n = AppLocalizations.of(
        tester.element(find.byType(HermesMessageActions)),
      )!;
      expect(find.byIcon(AppIcons.flagOutlined), findsNothing);
      expect(find.bySemanticsLabel(l10n.report), findsNothing);
      expect(find.byTooltip(l10n.report), findsNothing);
      for (final option in ['once', 'deny']) {
        final button = find.byKey(ValueKey('hermes-prompt-option-$option'));
        if (button.evaluate().isNotEmpty) {
          expect(tester.widget<ButtonStyleButton>(button).onPressed, isNull);
        }
      }
      const root = String.fromEnvironment('OPENCLAW_CARD_CAPTURE_ROOT');
      if (root.isEmpty) return;
      final RenderRepaintBoundary target = tester.renderObject(
        find.byKey(screen),
      );
      await tester.runAsync(() async {
        final image = await target.toImage(pixelRatio: 2);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        final dir = Directory(root);
        await dir.create(recursive: true);
        await File(
          '${dir.path}/openclaw_approval_denial_row_${brightness.name}_412dp.png',
        ).writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    });
  }
}
