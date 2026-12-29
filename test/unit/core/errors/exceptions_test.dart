// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';

final class _MinimalLoggableError with LoggableError {
  @override
  String get errorCode => AppErrorCode.apiUnclassified;
}

void main() {
  const appCodes = <String>[
    AppErrorCode.providerAuthenticationFailed,
    AppErrorCode.providerPaymentRequired,
    AppErrorCode.providerRateLimited,
    AppErrorCode.providerServiceUnavailable,
    AppErrorCode.providerContextLengthExceeded,
    AppErrorCode.providerContentPolicyViolation,
    AppErrorCode.providerModelNotFound,
    AppErrorCode.providerInvalidRequest,
    AppErrorCode.providerTimeout,
    AppErrorCode.providerNetworkError,
    AppErrorCode.providerApiError,
    AppErrorCode.providerFreeTierExhausted,
    AppErrorCode.providerFreeTierBusy,
    AppErrorCode.providerFreeTierClientLimit,
    AppErrorCode.providerFreeTierNamingLimit,
    AppErrorCode.providerFreeTierUnavailable,
    AppErrorCode.apiUnclassified,
  ];
  const providerCodes = <String>[
    ApiErrorCode.authError,
    ApiErrorCode.paymentRequired,
    ApiErrorCode.rateLimit,
    ApiErrorCode.serviceUnavailable,
    ApiErrorCode.contextLength,
    ApiErrorCode.contentPolicy,
    ApiErrorCode.modelNotFound,
    ApiErrorCode.invalidRequest,
    ApiErrorCode.timeout,
    ApiErrorCode.networkError,
    ApiErrorCode.apiError,
    ApiErrorCode.freeTierExhausted,
    ApiErrorCode.freeTierBusy,
    ApiErrorCode.freeTierClientLimit,
    ApiErrorCode.freeTierNamingLimit,
    ApiErrorCode.freeTierUnavailable,
  ];

  test('taxonomy codes are unique source-compatible diagnostic tokens', () {
    final allCodes = [...appCodes, ...providerCodes];
    final pattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');

    expect(allCodes.toSet(), hasLength(allCodes.length));
    expect(allCodes, everyElement(matches(pattern)));
  });

  test('OpenRouter provider codes map to stable app error codes', () {
    const mappings = <String, String>{
      ApiErrorCode.authError: AppErrorCode.providerAuthenticationFailed,
      ApiErrorCode.paymentRequired: AppErrorCode.providerPaymentRequired,
      ApiErrorCode.rateLimit: AppErrorCode.providerRateLimited,
      ApiErrorCode.serviceUnavailable: AppErrorCode.providerServiceUnavailable,
      ApiErrorCode.contextLength: AppErrorCode.providerContextLengthExceeded,
      ApiErrorCode.contentPolicy: AppErrorCode.providerContentPolicyViolation,
      ApiErrorCode.modelNotFound: AppErrorCode.providerModelNotFound,
      ApiErrorCode.invalidRequest: AppErrorCode.providerInvalidRequest,
      ApiErrorCode.timeout: AppErrorCode.providerTimeout,
      ApiErrorCode.networkError: AppErrorCode.providerNetworkError,
      ApiErrorCode.apiError: AppErrorCode.providerApiError,
      ApiErrorCode.freeTierExhausted: AppErrorCode.providerFreeTierExhausted,
      ApiErrorCode.freeTierBusy: AppErrorCode.providerFreeTierBusy,
      ApiErrorCode.freeTierClientLimit:
          AppErrorCode.providerFreeTierClientLimit,
      ApiErrorCode.freeTierNamingLimit:
          AppErrorCode.providerFreeTierNamingLimit,
      ApiErrorCode.freeTierUnavailable:
          AppErrorCode.providerFreeTierUnavailable,
    };

    for (final MapEntry(key: providerCode, value: appCode)
        in mappings.entries) {
      expect(
        OpenRouterException('safe', code: providerCode).errorCode,
        appCode,
        reason: providerCode,
      );
    }
  });

  test(
    'unclassified OpenRouter errors remain a dedicated countable bucket',
    () {
      expect(
        OpenRouterException('safe').errorCode,
        AppErrorCode.apiUnclassified,
      );
      expect(
        OpenRouterException('safe', code: 'future_provider_code').errorCode,
        AppErrorCode.apiUnclassified,
      );
    },
  );

  test('LoggableError fields are structured and privacy-safe', () {
    final error = OpenRouterException(
      'user content',
      code: ApiErrorCode.rateLimit,
      rawMessage: 'private raw response',
      statusCode: 429,
    );

    expect(error, isA<LoggableError>());
    expect(error.fields.keys, {'providerCode', 'reason', 'statusCode'});
    expect(error.fields['reason']!.encoded, 'rate_limited');
    expect(error.fields['providerCode']!.encoded, ApiErrorCode.rateLimit);
    expect(error.fields['statusCode']!.encoded, '429');
    expect(
      error.fields.values.map((value) => value.encoded),
      isNot(contains('user content')),
    );
    expect(
      error.fields.values.map((value) => value.encoded),
      isNot(contains('private raw response')),
    );
    expect(_MinimalLoggableError().fields, isEmpty);
  });
}
