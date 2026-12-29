// SPDX-License-Identifier: MIT
/// Apple pure BYOK builds have no Pro tier, so the one paywall surface
/// (P116's [UpgradePromptSheet]) must render nothing and dismiss itself if
/// anything ever routes to it on a gated build.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

void main() {
  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
  });

  testWidgets('renders nothing and pops on Apple pure BYOK builds', (
    tester,
  ) async {
    AppConfig.debugApplePureByokOverride = true;

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  builder: (_) => const UpgradePromptSheet(),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    // The sheet defangs itself: no paywall content, and the route pops.
    expect(find.byType(UpgradePromptSheet), findsNothing);
    expect(find.byType(DraggableScrollableSheet), findsNothing);
  });
}
