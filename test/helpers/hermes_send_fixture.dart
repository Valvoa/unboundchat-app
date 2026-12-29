// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

const hermesSendDeviceId = '11111111-1111-4111-8111-111111111111';
const hermesSendDeviceGeneration = '22222222-2222-4222-8222-222222222222';

Future<void> adoptHermesRecipient(
  HermesRecoveryRepository repository,
  String gatewayId, {
  String deviceId = hermesSendDeviceId,
  String deviceGeneration = hermesSendDeviceGeneration,
}) async {
  final prior = await repository.loadGatewayRecovery(gatewayId);
  await repository.adoptRecipient(
    HermesRecipientAdoption(
      gatewayId: gatewayId,
      registeredRecipientId: deviceId,
      registeredDeviceGeneration: deviceGeneration,
      protocol: HermesRecipientProtocol.version2,
      expectedStoredEpoch: prior == null
          ? null
          : HermesStoredRecipientEpoch(
              recipientId: prior.recipientId,
              deviceGeneration: prior.deviceGeneration,
            ),
    ),
  );
}

/// No policy backend: any HTTP call during local send preparation fails.
final class HermesSendFixture {
  HermesSendFixture({
    this.deviceId = hermesSendDeviceId,
    this.deviceGeneration = hermesSendDeviceGeneration,
  }) {
    dio = Dio();
    client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: dio,
      auth: _Auth(),
    );
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          handler.reject(
            DioException(
              requestOptions: options,
              error: StateError(
                'Send preparation must not request HTTP metadata',
              ),
            ),
          );
        },
      ),
    );
  }
  final String deviceId;
  final String deviceGeneration;
  late final Dio dio;
  late final HermesRelayClient client;
  Future<void> Function()? beforePrepare;
  List<Override> get overrides => [
    hermesRelayClientProvider.overrideWithValue(client),
  ];
  static Future<HermesSendFixture> create(WidgetTester tester) async =>
      HermesSendFixture();
  Future<HermesForegroundSend> prepare(
    ProviderContainer container,
    int conversationId,
    bool Function() current,
  ) async {
    await beforePrepare?.call();
    return prepareHermesSend(
      container,
      conversationId,
      callerIsCurrent: current,
    );
  }

  void dispose() => dio.close(force: true);
}

/// Settle local SQL and UI work. Outcome assertions belong to the caller.
Future<void> settleHermesSend(WidgetTester tester) async {
  for (var i = 0; i < 32; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 10));
  }
}

final class _Auth implements HermesRelayAuthSession {
  @override
  Future<bool> ensureValidToken() async => true;
  @override
  String? currentAccessToken() => 'synthetic-send-token';
  @override
  void verifyIdentity() {}
}
