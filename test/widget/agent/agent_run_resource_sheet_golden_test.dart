// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_resource_sheet.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('sources ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        var opened = 0;
        final sources = [
          for (var i = 1; i <= 4; i++)
            AgentRunSource(
              id: i,
              runId: 41,
              url: 'https://example.com/source-$i',
              title: 'Source $i: a reviewed report',
              sourceKind: AgentRunSourceKind.web,
              createdAt: DateTime(2026, 9, 28),
            ),
        ];
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: TextButton(
                  onPressed: () => AgentRunResourceSheet.showSources(
                    context: context,
                    sources: sources,
                    onOpenSource: (_) async => opened++,
                  ),
                  child: const Text('Open sources'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open sources'));
        await tester.pumpAndSettle();
        expect(find.text('Source 1: a reviewed report'), findsOneWidget);
        await expectLater(
          find.byType(Overlay).first,
          matchesGoldenFile(
            'goldens/run_resources_${brightness.name}_${formFactor.name}.png',
          ),
        );
        await tester.tap(find.byTooltip('Open source').first);
        await tester.pump();
        expect(opened, 1);
      });
    }
  }
}
