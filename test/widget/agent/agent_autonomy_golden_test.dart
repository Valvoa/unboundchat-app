// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_autonomy_selector.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_autonomy_sheet.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

class _DefaultAgentSettings extends AgentChatSettingsNotifier {
  @override
  AgentChatSettings build() => AgentChatSettings.defaults();
}

/// Frames content like the settings pane: canvas, gutters, desktop max width.
Widget _pane(Widget child) => Builder(
  builder: (context) => Scaffold(
    backgroundColor: context.chroma.canvas,
    body: SingleChildScrollView(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: RepaintBoundary(
            key: const ValueKey('autonomy-golden'),
            child: ColoredBox(
              color: context.chroma.canvas,
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: child,
              ),
            ),
          ),
        ),
      ),
    ),
  ),
);

Future<void> _expectGolden(String name) => expectLater(
  find.byKey(const ValueKey('autonomy-golden')),
  matchesGoldenFile('goldens/$name.png'),
);

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      final suffix = '${brightness.name}_${formFactor.name}';

      testWidgets('default autonomy selector $suffix golden', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: _pane(
            AgentAutonomySelector(
              value: AgentAutonomyMode.semiAutonomous,
              onChanged: (_) {},
            ),
          ),
        );
        expect(find.text('RECOMMENDED'), findsOneWidget);
        expect(
          find.text(
            'It can send and change things in your accounts without '
            'checking with you.',
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await _expectGolden('agent_autonomy_selector_$suffix');
      });

      testWidgets('per-chat autonomy selector $suffix golden', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: _pane(
            AgentAutonomySelector(
              value: null,
              allowDefault: true,
              defaultMode: AgentAutonomyMode.semiAutonomous,
              onChanged: (_) {},
            ),
          ),
        );
        expect(find.text('Use default (Semi-autonomous)'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _expectGolden('agent_autonomy_chat_selector_$suffix');
      });

      testWidgets('composer autonomy sheet $suffix golden', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            agentChatSettingsProvider.overrideWith(_DefaultAgentSettings.new),
            pendingAgentAutonomyProvider.overrideWithBuild(
              (_, notifier) => AgentAutonomyMode.fullyAutonomous,
            ),
          ],
          home: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: SingleChildScrollView(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: RepaintBoundary(
                      key: const ValueKey('autonomy-golden'),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: context.chroma.surface,
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(AppRadius.xl),
                          ),
                          border: Border.all(
                            color: context.chroma.borderStrong,
                          ),
                        ),
                        child: const AgentAutonomySheet(conversationId: null),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(find.text('This chat: Fully autonomous'), findsOneWidget);
        expect(
          find.text('Applies to this chat from your first message.'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await _expectGolden('agent_autonomy_sheet_$suffix');
        if (formFactor == DesignGoldenFormFactor.mobile) {
          await _expectGolden('autonomy_sheet_meter_${brightness.name}');
        }
      });

      testWidgets('composer autonomy chip $suffix golden', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences(
          values: {'helper_transcription_enabled': false},
        );
        final setup = createTestOverrides(models: [testModelClaude35]);
        addTearDown(setup.db.close);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            ...setup.overrides,
            ...streamOverrides(),
            selectedModelKeyProvider.overrideWithBuild(
              (_, notifier) => testModelClaude35.uniqueKey,
            ),
            agentChatSettingsProvider.overrideWith(_DefaultAgentSettings.new),
            runtimeComposerRouteProvider.overrideWith(
              (_) => RuntimeRoute.v2Agent,
            ),
          ],
          home: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 920),
                  child: RepaintBoundary(
                    key: const ValueKey('autonomy-golden'),
                    child: ChatInput(onSend: (_, _, {onAccepted}) => true),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(find.text('Semi-auto'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _expectGolden('agent_autonomy_composer_$suffix');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      });
    }
  }
}
