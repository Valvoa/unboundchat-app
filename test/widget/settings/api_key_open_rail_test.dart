// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/features/settings/domain/repositories/api_key_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';

import '../../helpers/test_app.dart';

class _PendingKeyRepository implements ApiKeyRepository {
  final validation = Completer<ApiKeyValidationResult>();

  @override
  Future<bool> hasApiKey(ApiProvider provider) async => false;

  @override
  Future<ApiKeyValidationResult> validateApiKey(
    ApiProvider provider,
    String key,
  ) => validation.future;

  @override
  Future<void> saveApiKey(ApiProvider provider, String key) async {}

  @override
  Future<void> deleteApiKey(ApiProvider provider) async {}

  @override
  Future<String?> getApiKey(ApiProvider provider) async => null;

  @override
  Future<List<ApiKey>> getConfiguredKeys() async => const [];
}

void main() {
  testWidgets('key scan lasts until validation ends; rejection marks field', (
    tester,
  ) async {
    final repository = _PendingKeyRepository();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          apiKeyRepositoryProvider.overrideWithValue(repository),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
        child: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
      ),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'sk-or-test-key-12345');
    final fieldStart = tester.getTopLeft(find.byType(TextField)).dx;
    await tester.tap(find.text('Save & Validate'));
    await tester.pump();
    expect(
      tester.widget<KeyField>(find.byType(KeyField)).state,
      KeyFieldState.busy,
    );

    await tester.pump(const Duration(seconds: 2));
    expect(
      tester.widget<KeyField>(find.byType(KeyField)).state,
      KeyFieldState.busy,
    );

    repository.validation.complete(const ApiKeyInvalid('Rejected key'));
    await tester.pump();
    expect(
      tester.widget<KeyField>(find.byType(KeyField)).state,
      KeyFieldState.bad,
    );
    expect(find.text('This key was rejected by OpenRouter.'), findsWidgets);
    final field = find.descendant(
      of: find.byType(KeyField),
      matching: find.byType(AnimatedContainer),
    );
    final decoration =
        tester.widget<AnimatedContainer>(field.first).decoration
            as BoxDecoration;
    expect(
      decoration.border!.top.color,
      tester.element(find.byType(KeyField)).chroma.danger,
    );
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.getTopLeft(find.byType(TextField)).dx, isNot(fieldStart));
  });
}
