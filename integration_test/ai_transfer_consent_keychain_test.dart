// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';

import 'diagnostic_package_guard.dart';

/// Run explicitly on a signed Apple test target. No account/network/real content
/// or existing credential namespace is accessed. This does not prove migration.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(requireDiagnosticPackage);

  testWidgets('Apple dedicated Keychain grants and absent account erasure', (
    tester,
  ) async {
    expect(
      Platform.isIOS || Platform.isMacOS,
      isTrue,
      reason: 'Native Apple qualification requires an Apple target',
    );
    final nonce = DateTime.now().microsecondsSinceEpoch;
    final absent = LocalDataIdentity.authenticated(
      'consent-native-absent-$nonce',
    );
    final account = LocalDataIdentity.authenticated(
      'consent-native-grant-$nonce',
    );
    final persistence = AppleAiTransferConsentPersistence();
    final store = AiTransferConsentStore(persistence);
    addTearDown(() async {
      await AiTransferConsentStore(persistence).eraseAccount(absent);
      await AiTransferConsentStore(persistence).eraseAccount(account);
    });
    await store.eraseAccount(absent);
    final scope = AiTransferConsentScope(
      destination: 'synthetic-provider',
      purpose: AiTransferPurpose.chat,
      data: {AiTransferData.text},
      disclosureRevision: 1,
      configurationGeneration: 'synthetic-config',
    );
    AiTransferConsentService create(AiTransferConsentStore owner) =>
        AiTransferConsentService(
          identity: account,
          store: owner,
          identityIsCurrent: () => true,
        )..configure('synthetic-config');
    final service = create(store);
    expect(await service.isAllowed(scope), isFalse);
    expect(await service.approve(service.beginReview(scope)), isTrue);
    final reopened = create(AiTransferConsentStore(persistence));
    expect(await reopened.isAllowed(scope), isTrue);
    expect(
      (await reopened.savedScopes()).single.fingerprint,
      scope.fingerprint,
    );
    await reopened.revoke();
    expect(
      await create(AiTransferConsentStore(persistence)).isAllowed(scope),
      isFalse,
    );
    final populated = create(AiTransferConsentStore(persistence));
    expect(await populated.approve(populated.beginReview(scope)), isTrue);
    await store.eraseAccount(account);
    expect(
      await create(AiTransferConsentStore(persistence)).isAllowed(scope),
      isFalse,
    );
  });
}
