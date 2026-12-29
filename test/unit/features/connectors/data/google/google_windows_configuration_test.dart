// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_account_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_secure_account_store.dart';
import 'package:unboundchat/shared/providers/google_auth_capabilities_provider.dart';

import '../../../../../helpers/fake_connector_secure_account_store.dart';
import '../../../../../helpers/fake_google_sign_in_port.dart';
import '../../../../../helpers/service_failure_logs.dart';
import '../../../../../helpers/test_database.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test(
    'Windows without enrollment configuration reports the missing desktop ID',
    () async {
      // The ordinary production test defines deliberately have no dedicated
      // Desktop-app ID. Never substitute the configured account Web client.
      expect(
        const String.fromEnvironment('GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID'),
        isEmpty,
      );
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final logs = captureServiceFailureLogs();
      final db = createTestDatabase();
      final secrets = FakeConnectorSecureAccountStore();
      final native = FakeGoogleSignInPort()..supported = false;
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          connectorSecureAccountStoreProvider.overrideWithValue(secrets),
          googleSignInPortProvider.overrideWithValue(native),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await native.events.close();
        await db.close();
      });
      expect(container.read(googleConnectorAvailableProvider), isTrue);
      await expectLater(
        container.read(googleConnectorAccountServiceProvider).connect(),
        throwsA(
          isA<GoogleConnectorAuthException>().having(
            (error) => error.type,
            'type',
            GoogleConnectorAuthErrorType.authUnavailable,
          ),
        ),
      );
      expect(native.calls, isEmpty);
      expect(secrets.values, isEmpty);
      expect(
        await container
            .read(connectorMetadataRepositoryProvider)
            .listAccounts(),
        isEmpty,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=auth.connector_action.failed'),
            contains('phase=desktop_configuration'),
            contains('reason=client_id_missing'),
            contains('errorCode=connector_google_auth_unavailable'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('apps.googleusercontent.com')));
    },
  );
}
