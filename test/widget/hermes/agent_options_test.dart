// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_gateway_section.dart';

import '../../helpers/test_app.dart';

void main() {
  for (final canRevoke in [false, true]) {
    testWidgets('listed agent options open with revoke available=$canRevoke', (
      tester,
    ) async {
      await initTestPreferences();
      await tester.pumpWidget(
        createTestApp(
          overrides: [],
          child: Scaffold(
            body: HermesGatewayHead(
              gatewayId: 'saved-agent',
              connected: null,
              label: 'Hermes',
              freshness: HermesTopologyFreshness.coldLocal,
              checking: false,
              canRevoke: canRevoke,
              onRevokeGateway: () {},
            ),
          ),
        ),
      );
      await tester.tap(
        find.byKey(const ValueKey('hermes-gateway-actions-saved-agent')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Rename'), findsOneWidget);
      final remove = tester.widget<PopupMenuItem<dynamic>>(
        find.ancestor(
          of: find.text('Remove this agent'),
          matching: find.byWidgetPredicate((w) => w is PopupMenuItem),
        ),
      );
      expect(remove.enabled, canRevoke);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
