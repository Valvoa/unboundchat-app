// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/edit_endpoint_screen.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/self_hosted_endpoints_screen.dart';

import '../../helpers/test_app.dart';

class _Endpoints extends SelfHostedEndpointsNotifier {
  @override
  Future<List<SelfHostedEndpoint>> build() async => [
    SelfHostedEndpoint(
      id: 'local',
      name: 'Local server',
      baseUrl: 'http://127.0.0.1:11434/v1',
      createdAt: DateTime(2026),
    ),
  ];
}

void main() {
  testWidgets('configured list has one Add Endpoint action', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [selfHostedEndpointsProvider.overrideWith(_Endpoints.new)],
        child: const SelfHostedEndpointsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Local server'), findsOneWidget);
    expect(find.text('Add Endpoint'), findsOneWidget);

    await tester.tap(find.text('Add Endpoint'));
    await tester.pumpAndSettle();
    expect(find.byType(EditEndpointScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
