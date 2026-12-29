// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/api_key_required_sheet.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';

import '../../helpers/test_app.dart';

class _EmptyKeys extends SecureStorageService {
  @override
  Future<bool> hasApiKey(ApiProvider provider) async => false;
  @override
  Future<List<ApiProvider>> getConfiguredProviders() async => [];
}

void main() {
  setUp(initTestPreferences);

  testWidgets('each provider row opens its matching key setup', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [secureStorageProvider.overrideWithValue(_EmptyKeys())],
        child: const Scaffold(body: ApiKeyRequiredSheet()),
      ),
    );
    for (final provider in [ApiProvider.openAi, ApiProvider.google]) {
      await tester.ensureVisible(find.text(provider.displayName));
      await tester.tap(find.text(provider.displayName));
      await tester.pumpAndSettle();
      final setup = tester.widget<ApiKeySetupScreen>(
        find.byType(ApiKeySetupScreen),
      );
      expect(setup.provider, provider);
      Navigator.of(tester.element(find.byType(ApiKeySetupScreen))).pop();
      await tester.pumpAndSettle();
    }
  });
}
