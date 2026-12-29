// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_connection_provider.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/edit_endpoint_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';

import '../../helpers/test_app.dart';

const _marker = 'PRIVATE_ENDPOINT_CREDENTIAL_MARKER';

final class _ThrowingConnectionTester extends SelfHostedConnectionTester {
  const _ThrowingConnectionTester();

  @override
  Future<ConnectionTestResult> testConnection({
    required String baseUrl,
    required String? apiKey,
    required String endpointId,
    required String endpointName,
  }) {
    throw StateError(_marker);
  }
}

final class _ThrowingEndpointsNotifier extends SelfHostedEndpointsNotifier {
  @override
  Future<List<SelfHostedEndpoint>> build() async => [];

  @override
  Future<SelfHostedEndpoint> addEndpoint({
    required String name,
    required String baseUrl,
    String? apiKey,
  }) {
    throw StateError(_marker);
  }
}

void main() {
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
  });

  Future<AppLocalizations> pumpForm(WidgetTester tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          selfHostedConnectionTesterProvider.overrideWithValue(
            const _ThrowingConnectionTester(),
          ),
          selfHostedEndpointsProvider.overrideWith(
            _ThrowingEndpointsNotifier.new,
          ),
        ],
        child: const EditEndpointScreen(),
      ),
    );
    await tester.pump();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(EditEndpointScreen)),
    )!;
    await tester.enterText(find.byType(TextFormField).at(0), 'Private server');
    await tester.enterText(
      find.descendant(
        of: find.byType(KeyField),
        matching: find.byType(TextField),
      ),
      'http://127.0.0.1:11434/v1',
    );
    await tester.pump();
    return l10n;
  }

  testWidgets('connection-test exception is replaced with localized copy', (
    tester,
  ) async {
    final l10n = await pumpForm(tester);

    await tester.tap(find.text(l10n.selfHostedTestConnection));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text(l10n.selfHostedTestFailed(l10n.unknownError)),
      findsOneWidget,
    );
    expect(find.textContaining(_marker), findsNothing);
    expect(
      logLines.any(
        (line) => line.contains(
          'event=${LogEvents.modelSelfHostedEndpointTestFailed.id}',
        ),
      ),
      isTrue,
    );
  });

  testWidgets('endpoint-save exception is replaced with localized copy', (
    tester,
  ) async {
    final l10n = await pumpForm(tester);

    final saveButton = find.byWidgetPredicate(
      (widget) =>
          widget is CtaButton && widget.label == l10n.selfHostedAddEndpoint,
    );
    await tester.ensureVisible(saveButton);
    await tester.pump();
    await tester.tap(saveButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text(l10n.failedToSave(l10n.unknownError)), findsOneWidget);
    expect(find.textContaining(_marker), findsNothing);
    expect(
      logLines.any(
        (line) => line.contains(
          'event=${LogEvents.modelSelfHostedEndpointSaveFailed.id}',
        ),
      ),
      isTrue,
    );
  });
}
