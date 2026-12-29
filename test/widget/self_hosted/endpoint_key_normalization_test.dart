// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/edit_endpoint_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';

import '../../helpers/test_app.dart';

void main() {
  late List<String> logs;

  setUp(() async {
    await initTestPreferences();
    SecureStorageReadCache.clearAll();
    FlutterSecureStorage.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  for (final (key, save) in [
    ('   ', true),
    ('   ', false),
    ('sk-abcédef', true),
    ('sk-abc def', true),
  ]) {
    testWidgets('endpoint key "$key" is refused in the field on '
        '${save ? 'save' : 'test'}', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            secureStorageProvider.overrideWithValue(SecureStorageService()),
          ],
          child: const EditEndpointScreen(),
        ),
      );
      await tester.pump();
      final element = tester.element(find.byType(EditEndpointScreen));
      final container = ProviderScope.containerOf(element);
      final l10n = AppLocalizations.of(element)!;
      await tester.enterText(find.byType(TextFormField).first, 'Fixture');
      await tester.enterText(
        find.descendant(
          of: find.byType(KeyField),
          matching: find.byType(TextField),
        ),
        'https://localhost:1234/v1',
      );
      await tester.enterText(find.byType(TextFormField).last, key);
      final action = save
          ? find.byWidgetPredicate(
              (widget) =>
                  widget is CtaButton &&
                  widget.label == l10n.selfHostedAddEndpoint,
            )
          : find.text(l10n.selfHostedTestConnection);
      await tester.ensureVisible(action);
      await tester.tap(action);
      // The field error appears through a post-frame setState.
      await tester.pump();
      await tester.pump();
      expect(find.byType(EditEndpointScreen), findsOneWidget);
      // The field keeps a zero-size copy of the error in its decoration.
      expect(find.text(l10n.apiKeyInvalidCharacters), findsWidgets);
      expect(logs.where((line) => line.contains('phase=key_load')), isEmpty);
      expect(
        logs.join(),
        isNot(contains('event=model.self_hosted_endpoint_save.failed')),
      );
      expect(find.text(l10n.failedToSave(l10n.apiKeyRejected)), findsNothing);
      expect(
        find.text(l10n.selfHostedTestFailed(l10n.apiKeyRejected)),
        findsNothing,
      );
      expect(
        await tester.runAsync(
          container.read(selfHostedEndpointRepositoryProvider).getEndpoints,
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
