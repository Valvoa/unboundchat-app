// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/screens/stats_screen.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/service_failure_logs.dart';

class _Service extends Mock implements OpenRouterService {}

void main() {
  setUp(initTestPreferences);
  testWidgets('configured fetch failure reaches existing logged error state', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);
    final service = _Service();
    when(() => service.isFreeTier).thenReturn(false);
    when(service.getBalance).thenThrow(
      OpenRouterException(
        'private-failure-content',
        code: ApiErrorCode.networkError,
      ),
    );
    await tester.pumpWidget(
      createTestApp(
        child: const StatsScreen(),
        overrides: [
          ...fixture.overrides,
          ...streamOverrides(),
          asyncOpenRouterServiceProvider.overrideWith((_) async => service),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Failed to load balance'), findsOneWidget);
    expect(find.textContaining('Configure API key'), findsNothing);
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.render_section.degraded'),
          contains('entityKind=stats_screen'),
          contains('errorCode=provider_network_error'),
        ),
      ),
    );
    expect(logs.join('\n'), isNot(contains('private-failure-content')));
  });
}
