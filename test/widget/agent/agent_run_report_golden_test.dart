// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';
import 'package:unboundchat/features/agent/domain/agent_run_post_mortem.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_post_mortem_card.dart';

import '../../helpers/design_golden_harness.dart';

const failedRunFixture = AgentRunPostMortem(
  category: AgentFailureCategory.network,
  statusReason: null,
  failingCapability: 'agent_fetch_url',
  failingHost: 'example.com',
  modelUsed: 'openai/gpt-5-mini',
  stepsCompleted: 3,
  elapsed: Duration(seconds: 12),
  artifactsWritten: 1,
  recommendedActions: [AgentPostMortemAction.retry],
  connectorRecoveryHandled: false,
  toolIterationLimit: null,
);

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    testWidgets('failed run Report problem ${brightness.name} 320 1.3', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const boundary = ValueKey('failed-run-report');
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        textScale: 1.3,
        home: Scaffold(
          body: Column(
            children: [
              RepaintBoundary(
                key: boundary,
                child: Builder(
                  builder: (context) => ColoredBox(
                    color: context.chroma.canvas,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: AgentRunPostMortemCard(
                        postMortem: failedRunFixture,
                        onRetryRequested: () {},
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      await expectLater(
        find.byKey(boundary),
        matchesGoldenFile(
          'goldens/agent_run_report_320_${brightness.name}.png',
        ),
      );
      expect(tester.takeException(), isNull);
    });
  }
}
