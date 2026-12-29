// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/data/repositories/self_hosted_endpoint_repository.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_api_key_edit.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/edit_endpoint_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/test_app.dart';

/// Loads [storedKey] for every endpoint; no key unless one is given.
class _EmptyKeyRepository extends SelfHostedEndpointRepository {
  _EmptyKeyRepository({this.storedKey})
    : super(secureStorage: SecureStorageService());

  final String? storedKey;

  @override
  Future<String?> getApiKey(String endpointId) async => storedKey;
}

/// Records deletes and key edits instead of writing them.
class _DeletingEndpoints extends SelfHostedEndpointsNotifier {
  int deleted = 0;
  final edits = <SelfHostedApiKeyEdit>[];

  @override
  Future<List<SelfHostedEndpoint>> build() async => [];

  @override
  Future<void> deleteEndpoint(String endpointId) async {
    deleted++;
  }

  @override
  Future<void> updateEndpoint(
    SelfHostedEndpoint updated, {
    required SelfHostedApiKeyEdit apiKeyEdit,
  }) async {
    edits.add(apiKeyEdit);
  }
}

void main() {
  testWidgets('edit endpoint requires confirmation before removal', (
    tester,
  ) async {
    final notifier = _DeletingEndpoints();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          selfHostedEndpointRepositoryProvider.overrideWithValue(
            _EmptyKeyRepository(),
          ),
          selfHostedEndpointsProvider.overrideWith(() => notifier),
        ],
        child: EditEndpointScreen(
          endpoint: SelfHostedEndpoint(
            id: 'test-endpoint',
            name: 'Local model server',
            baseUrl: 'http://127.0.0.1:11434/v1',
            createdAt: DateTime(2026),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.ensureVisible(find.text('Delete Endpoint'));
    await tester.tap(find.text('Delete Endpoint'));
    await tester.pumpAndSettle();
    expect(notifier.deleted, 0);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(notifier.deleted, 0);

    await tester.tap(find.text('Delete Endpoint'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(notifier.deleted, 1);
    expect(tester.takeException(), isNull);
  });

  for (final (key, unsendable) in [('sk-abcédef', true), ('   ', false)]) {
    testWidgets('replacing a stored key with "$key" is refused in the field', (
      tester,
    ) async {
      final notifier = _DeletingEndpoints();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            selfHostedEndpointRepositoryProvider.overrideWithValue(
              _EmptyKeyRepository(storedKey: 'sk-stored'),
            ),
            selfHostedEndpointsProvider.overrideWith(() => notifier),
          ],
          child: EditEndpointScreen(
            endpoint: SelfHostedEndpoint(
              id: 'stored',
              name: 'Local server',
              baseUrl: 'https://localhost:1234/v1',
              createdAt: DateTime(2026),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(EditEndpointScreen)),
      )!;
      await tester.tap(find.text(l10n.selfHostedReplaceApiKey));
      await tester.pump();
      await tester.enterText(find.byType(TextFormField).last, key);
      final save = find.byWidgetPredicate(
        (widget) => widget is CtaButton && widget.label == l10n.save,
      );
      await tester.ensureVisible(save);
      await tester.tap(save);
      // The field error appears through a post-frame setState.
      await tester.pump();
      await tester.pump();
      expect(find.byType(EditEndpointScreen), findsOneWidget);
      // The field keeps a zero-size copy of the error in its decoration.
      expect(
        find.text(l10n.apiKeyInvalidCharacters),
        unsendable ? findsWidgets : findsNothing,
      );
      expect(
        find.text(l10n.pleaseEnterApiKey),
        unsendable ? findsNothing : findsWidgets,
      );
      expect(notifier.edits, isEmpty);
      expect(find.text(l10n.failedToSave(l10n.apiKeyRejected)), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
