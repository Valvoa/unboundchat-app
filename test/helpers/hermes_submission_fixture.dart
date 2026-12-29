// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:test/test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';

import 'hermes_send_fixture.dart';

/// Prepares a real local account, conversation and registered recipient.
Future<({HermesForegroundSend owner})> prepareHermesSubmission(
  String gatewayId,
  String channelId, {
  String deviceId = hermesSendDeviceId,
  String deviceGeneration = hermesSendDeviceGeneration,
  HermesSendFixture? sendFixture,
}) async {
  final identity = LocalDataIdentity.authenticated('synthetic-client-review');
  final db = AppDatabase.forTesting(
    NativeDatabase.memory(),
    localDataIdentity: identity,
  );
  addTearDown(db.close);
  final repository = DriftHermesMessengerRepository(db);
  final conversation = await repository.bindChannel(
    gatewayId: gatewayId,
    localDeviceId: deviceId,
    channelId: channelId,
    displayName: 'Synthetic transport',
  );
  await adoptHermesRecipient(
    repository,
    gatewayId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
  );
  final metadata =
      sendFixture ??
      HermesSendFixture(deviceId: deviceId, deviceGeneration: deviceGeneration);
  expect(metadata.deviceId, deviceId);
  expect(metadata.deviceGeneration, deviceGeneration);
  addTearDown(metadata.dispose);
  final container = ProviderContainer(
    overrides: [
      ...metadata.overrides,
      databaseProvider.overrideWithValue(db),
      hermesMessengerRepositoryProvider.overrideWithValue(repository),
      hermesRecoveryRepositoryProvider.overrideWithValue(repository),
    ],
  );
  addTearDown(container.dispose);
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  final reviewed = await metadata.prepare(
    container,
    conversation.conversationId,
    () => true,
  );
  expect(reviewed, isNotNull);
  return (owner: reviewed);
}

/// Confirms physical requests omit the obsolete binding header.
void expectHermesContentWithoutBinding(
  List<RequestOptions> requests, {
  String? expectedAuthorization,
}) {
  final content = requests
      .where(
        (request) =>
            request.method == 'POST' &&
            [
              'messages',
              'actions',
              'media',
            ].contains(request.uri.pathSegments.last),
      )
      .toList();
  expect(content, isNotEmpty);
  for (final request in content) {
    if (expectedAuthorization != null) {
      expect(request.headers['Authorization'], expectedAuthorization);
    }
    expect(
      request.headers.keys.map((k) => k.toLowerCase()),
      isNot(contains('x-unbound-transfer-binding')),
    );
    if (request.data is! Map || (request.data as Map)['type'] != 'stop_run') {
      expect(request.followRedirects, isFalse);
    }
  }
}
