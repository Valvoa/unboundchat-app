// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/google_connector_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/connectors_section.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  group('ConnectorsSection', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('shows the Google tile with live status and opens the '
        'connector settings screen', (tester) async {
      final (overrides: overrides, db: _) = createTestOverrides();

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            googleConnectorSettingsSnapshotProvider.overrideWith(
              (_) => Stream.value(GoogleConnectorSettingsSnapshot.empty),
            ),
          ],
          child: const ConnectorsSection(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('CONNECTORS'), findsOneWidget);
      expect(find.text('Google connectors'), findsOneWidget);
      expect(
        find.textContaining('Let Agent Mode use your Drive'),
        findsOneWidget,
      );
      expect(find.text('Not Connected'), findsOneWidget);

      await tester.tap(find.text('Google connectors'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(GoogleConnectorSettingsScreen), findsOneWidget);
    });
  });
}
