// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart'
    as settings;
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import '../../../../../helpers/test_app.dart';

void main() {
  testWidgets('AboutSection omits crash probes in the default build', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          settings.analyticsEnabledProvider.overrideWithBuild(
            (ref, notifier) => false,
          ),
          appVersionProvider.overrideWith((_) async => '1.0.0+1'),
          isDebugBuildProvider.overrideWithValue(false),
        ],
        child: const Scaffold(
          body: SingleChildScrollView(child: AboutSection()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Crash probe: coded'), findsNothing);
    expect(find.text('Crash probe: uncoded'), findsNothing);
  });
}
