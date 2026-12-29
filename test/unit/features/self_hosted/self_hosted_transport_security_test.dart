// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';

void main() {
  group('SelfHostedService transport security', () {
    test('rejects a credential over cleartext HTTP', () {
      expect(
        () => SelfHostedService(
          baseUrl: 'http://192.168.1.20:11434/v1',
          apiKey: 'secret',
          dio: Dio(),
        ),
        throwsA(
          isA<SelfHostedTransportException>().having(
            (error) => error.issue,
            'issue',
            SelfHostedTransportIssue.httpsRequiredWithApiKey,
          ),
        ),
      );
    });

    test('allows credential-free HTTP only for explicit local addresses', () {
      expect(
        () =>
            SelfHostedService(baseUrl: 'http://gateway.example/v1', dio: Dio()),
        throwsA(
          isA<SelfHostedTransportException>().having(
            (error) => error.issue,
            'issue',
            SelfHostedTransportIssue.httpRequiresLocalAddress,
          ),
        ),
      );

      for (final baseUrl in [
        'http://localhost:11434/v1',
        'http://127.0.0.1:11434/v1',
        'http://10.0.0.2/v1',
        'http://172.16.0.2/v1',
        'http://192.168.1.20/v1',
      ]) {
        expect(
          () => SelfHostedService(baseUrl: baseUrl, dio: Dio()),
          returnsNormally,
        );
      }
    });
  });
}
