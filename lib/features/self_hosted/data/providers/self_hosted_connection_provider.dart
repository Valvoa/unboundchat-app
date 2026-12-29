// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/network/http_client_factory.dart';
import '../../../../services/api/self_hosted_service.dart';

export '../../../../services/api/self_hosted_service.dart'
    show ConnectionTestResult, ConnectionTestFailureCode;

final selfHostedConnectionTesterProvider = Provider<SelfHostedConnectionTester>(
  (ref) {
    return SelfHostedConnectionTester(
      httpClientFactory: ref.watch(httpClientFactoryProvider),
    );
  },
);

/// Thin adapter for testing an endpoint before it has been persisted.
class SelfHostedConnectionTester {
  const SelfHostedConnectionTester({this.httpClientFactory = createHttpClient});

  final HttpClientFactory httpClientFactory;

  Future<ConnectionTestResult> testConnection({
    required String baseUrl,
    required String? apiKey,
    required String endpointId,
    required String endpointName,
  }) {
    final service = SelfHostedService(
      baseUrl: baseUrl,
      httpClientFactory: httpClientFactory,
      storedCredential: true,
      apiKey: apiKey,
    );
    return service.testConnection(
      endpointId: endpointId,
      endpointName: endpointName,
    );
  }
}
