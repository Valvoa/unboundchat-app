// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';

void main() {
  test('GeminiException maps every provider discriminator', () {
    _expectStringDiscriminatorMappings(
      create: (code) => GeminiException('private prompt text', code: code),
      mappings: const {
        'auth_error': AppErrorCode.providerAuthenticationFailed,
        'rate_limit': AppErrorCode.providerRateLimited,
        'service_error': AppErrorCode.providerServiceUnavailable,
        'invalid_request': AppErrorCode.providerInvalidRequest,
        'not_found': AppErrorCode.providerModelNotFound,
        'timeout': AppErrorCode.providerTimeout,
        'network_error': AppErrorCode.providerNetworkError,
        'api_error': AppErrorCode.providerApiError,
      },
    );
  });

  test('OpenAIException maps every provider discriminator', () {
    _expectStringDiscriminatorMappings(
      create: (code) => OpenAIException('private prompt text', code: code),
      mappings: const {
        'auth_error': AppErrorCode.providerAuthenticationFailed,
        'rate_limit': AppErrorCode.providerRateLimited,
        'service_unavailable': AppErrorCode.providerServiceUnavailable,
        'timeout': AppErrorCode.providerTimeout,
        'network_error': AppErrorCode.providerNetworkError,
        'api_error': AppErrorCode.providerApiError,
      },
    );
  });

  test('SelfHostedException maps endpoint not_found as invalid request', () {
    _expectStringDiscriminatorMappings(
      create: (code) =>
          SelfHostedException('private response text', code: code),
      mappings: const {
        'auth_error': AppErrorCode.providerAuthenticationFailed,
        'service_unavailable': AppErrorCode.providerServiceUnavailable,
        'not_found': AppErrorCode.providerInvalidRequest,
        'timeout': AppErrorCode.providerTimeout,
        'connection_refused': AppErrorCode.providerNetworkError,
        'network_error': AppErrorCode.providerNetworkError,
        'api_error': AppErrorCode.providerApiError,
      },
    );
  });

  test('SelfHostedTransportException maps each rejected setting', () {
    const expectedTokens = {
      SelfHostedTransportIssue.invalidUrl: 'invalid_url',
      SelfHostedTransportIssue.httpsRequiredWithApiKey:
          'https_required_with_api_key',
      SelfHostedTransportIssue.httpRequiresLocalAddress:
          'http_requires_local_address',
    };

    for (final entry in expectedTokens.entries) {
      final error = SelfHostedTransportException(entry.key);

      expect(error, isA<LoggableError>());
      expect(
        error.errorCode,
        AppErrorCode.providerInvalidRequest,
        reason: entry.key.name,
      );
      expect(error.fields.keys, {'transportIssue'});
      expect(error.fields['transportIssue']!.encoded, entry.value);
    }
  });
}

void _expectStringDiscriminatorMappings({
  required LoggableError Function(String? code) create,
  required Map<String, String> mappings,
}) {
  for (final entry in mappings.entries) {
    final error = create(entry.key);

    expect(error, isA<LoggableError>());
    expect(error.errorCode, entry.value, reason: entry.key);
    expect(error.fields.keys, {'providerCode'});
    expect(error.fields['providerCode']!.encoded, entry.key);
    expect(
      error.fields.values.map((value) => value.encoded),
      isNot(contains('private prompt text')),
    );
    expect(
      error.fields.values.map((value) => value.encoded),
      isNot(contains('private transcript text')),
    );
    expect(
      error.fields.values.map((value) => value.encoded),
      isNot(contains('private response text')),
    );
  }

  final uncoded = create(null);
  expect(uncoded.errorCode, AppErrorCode.apiUnclassified);
  expect(uncoded.fields, isEmpty);

  final unknown = create('future_provider_code');
  expect(unknown.errorCode, AppErrorCode.apiUnclassified);
  expect(unknown.fields.keys, {'providerCode'});
  expect(unknown.fields['providerCode']!.encoded, 'future_provider_code');
}
