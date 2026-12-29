// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/data/repositories/self_hosted_endpoint_repository.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';

import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/mock_secure_storage_service.dart';

class _LoopbackHttp extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'retained non-Apple client sends zero requests after disable',
    () => HttpOverrides.runWithHttpOverrides(() async {
      SharedPreferences.setMockInitialValues({});
      final storage = MockSecureStorageService();
      when(() => storage.read(any())).thenAnswer((_) async => null);
      when(() => storage.delete(any())).thenAnswer((_) async {});
      final repository = SelfHostedEndpointRepository(secureStorage: storage);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      server.listen((request) async {
        requests++;
        await request.drain<void>();
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write('data: [DONE]\n\n');
        await request.response.close();
      });
      final endpoint = await repository.addEndpoint(
        name: 'Synthetic local server',
        baseUrl: 'http://127.0.0.1:${server.port}',
      );
      final container = ProviderContainer(
        overrides: [
          selfHostedEndpointRepositoryProvider.overrideWithValue(repository),
          aiTransferConsentApplePlatformProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      await container.read(selfHostedEndpointsProvider.future);
      final client = (await container.read(
        selfHostedServiceProvider(endpoint.id).future,
      ))!;
      await client
          .streamMessage(modelId: 'test', messages: const [])
          .drain<void>();
      expect(requests, 1);
      // Bypass notifier refresh: final admission must consult persisted authority
      // even when a caller retains both the catalog and the old service instance.
      await repository.toggleEndpoint(endpoint.id, false);
      requests = 0;
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      Object? failure;
      try {
        await client
            .streamMessage(
              modelId: 'test',
              messages: const [
                {'role': 'user', 'content': 'private-canary'},
              ],
            )
            .drain<void>();
      } catch (error) {
        failure = error;
      }
      expect(requests, 0);
      expect(failure, isNotNull);
      expect(
        logs.lines,
        contains(contains('event=ui.privacy_setting.blocked')),
      );
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
      await container.read(selfHostedEndpointsProvider.notifier).refresh();
      expect(
        await container.read(selfHostedServiceProvider(endpoint.id).future),
        isNull,
      );
    }, _LoopbackHttp()),
  );
}
