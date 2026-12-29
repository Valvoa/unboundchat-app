// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/support/domain/developer_contact.dart';
import 'package:unboundchat/features/support/data/repositories/developer_contact_repository.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('contact sent ${brightness.name} ${formFactor.name} golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            syncUserEmailProvider.overrideWithValue(null),
            developerContactRepositoryProvider.overrideWithValue(
              DeveloperContactRepository(
                analytics: AnalyticsService(),
                sendOverride: (_) async {},
              ),
            ),
          ],
          home: const _ContactLaunch(report: false),
        );
        await tester.tap(find.text('Open'));
        await tester.pump();
        await tester.enterText(
          find.byType(TextFormField),
          'reader@example.com',
        );
        await tester.tap(find.text('Send'));
        await tester.pump();
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/contact_sent_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      for (final report in [false, true]) {
        testWidgets(
          '${report ? 'report' : 'contact'} ${brightness.name} ${formFactor.name} golden',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              overrides: [syncUserEmailProvider.overrideWithValue(null)],
              home: _ContactLaunch(report: report),
            );
            await tester.tap(find.text('Open'));
            await tester.pump();
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile(
                'goldens/${report ? 'report' : 'contact'}_sheet_${brightness.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
  }
}

class _ContactLaunch extends StatelessWidget {
  const _ContactLaunch({required this.report});

  final bool report;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: TextButton(
        onPressed: () => showContactDeveloperSheet(
          context: context,
          initialReason: report ? ContactReason.reportAiContent : null,
          contentOverride: report ? 'Example answer for review.' : null,
        ),
        child: const Text('Open'),
      ),
    ),
  );
}
