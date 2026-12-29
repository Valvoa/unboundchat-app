// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/analytics/crash_report_classifier.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';

void main() {
  group('CrashReportClassifier', () {
    test('pins every existing suppression reason', () {
      const cases = <(String, String)>[
        (
          'AuthRetryableFetchException: SocketException: '
              'Failed host lookup',
          'transient_supabase_auth_network_error',
        ),
        (
          'AuthApiException: refresh_token_not_found',
          'expected_supabase_auth_session_failure',
        ),
        (
          'OpenRouterException: Rate limit exceeded',
          'expected_openrouter_failure',
        ),
        (
          'GeminiException: Network error (code: network_error)',
          'expected_gemini_failure',
        ),
        (
          'SelfHostedException: Request failed (code=api_error)',
          'expected_self_hosted_network_failure',
        ),
        (
          'HttpException: Connection closed while receiving data, '
              'uri = https://openrouter.ai/api/v1/chat/completions',
          'expected_provider_http_failure',
        ),
        ('android.os.DeadSystemRuntimeException', 'android_system_server_died'),
        (
          'PlatformException(already_active, '
              'Image picker is already active)',
          'duplicate_image_picker_request',
        ),
      ];

      for (final (text, reason) in cases) {
        expect(
          CrashReportClassifier.suppressionReasonForTexts([text]),
          reason,
          reason: text,
        );
      }
    });

    test('pins near misses that must remain reportable', () {
      expect(
        CrashReportClassifier.suppressionReason(
          OpenRouterException('Invalid API key', code: ApiErrorCode.authError),
        ),
        isNull,
      );
      expect(
        CrashReportClassifier.suppressionReason(
          const AuthApiException(
            'Email not confirmed',
            statusCode: '400',
            code: 'email_not_confirmed',
          ),
        ),
        isNull,
      );
      expect(
        CrashReportClassifier.suppressionReason(
          HttpException(
            'Connection closed while receiving data',
            uri: Uri.parse('https://example.com/v1/messages'),
          ),
        ),
        isNull,
      );
      expect(
        CrashReportClassifier.suppressionReason(
          PlatformException(
            code: 'camera_unavailable',
            message: 'Camera is unavailable',
          ),
        ),
        isNull,
      );
      expect(
        CrashReportClassifier.suppressionReason(
          OpenAIException('Rate limit exceeded', code: 'rate_limit'),
        ),
        isNull,
      );
    });

    group('obfuscation-safe provider object classification', () {
      test(
        'suppresses allowlisted OpenRouter discriminators with opaque text',
        () {
          const codes = <String>[
            ApiErrorCode.serviceUnavailable,
            ApiErrorCode.timeout,
            ApiErrorCode.networkError,
          ];

          for (final code in codes) {
            expect(
              CrashReportClassifier.suppressionReason(
                OpenRouterException('opaque', code: code),
              ),
              'expected_openrouter_failure',
              reason: code,
            );
          }
        },
      );

      test('leaves ambiguous OpenRouter discriminators reportable', () {
        const codes = <String?>[
          null,
          ApiErrorCode.authError,
          ApiErrorCode.paymentRequired,
          ApiErrorCode.rateLimit,
          ApiErrorCode.contextLength,
          ApiErrorCode.contentPolicy,
          ApiErrorCode.modelNotFound,
          ApiErrorCode.invalidRequest,
          ApiErrorCode.apiError,
          ApiErrorCode.freeTierExhausted,
          ApiErrorCode.freeTierBusy,
          ApiErrorCode.freeTierClientLimit,
          ApiErrorCode.freeTierNamingLimit,
          ApiErrorCode.freeTierUnavailable,
          'stream_error',
          'future_provider_code',
        ];

        for (final code in codes) {
          expect(
            CrashReportClassifier.suppressionReason(
              OpenRouterException('opaque', code: code),
            ),
            isNull,
            reason: '$code',
          );
        }
      });

      test('suppresses allowlisted Gemini discriminators with opaque text', () {
        const codes = <String>[
          'auth_error',
          'rate_limit',
          'service_error',
          'timeout',
          'network_error',
        ];

        for (final code in codes) {
          expect(
            CrashReportClassifier.suppressionReason(
              GeminiException('opaque', code: code),
            ),
            'expected_gemini_failure',
            reason: code,
          );
        }
      });

      test('leaves non-allowlisted Gemini discriminators reportable', () {
        const codes = <String?>[
          null,
          'invalid_request',
          'not_found',
          'api_error',
          'future_provider_code',
        ];

        for (final code in codes) {
          expect(
            CrashReportClassifier.suppressionReason(
              GeminiException('opaque', code: code),
            ),
            isNull,
            reason: '$code',
          );
        }
      });

      test(
        'suppresses allowlisted self-hosted discriminators with opaque text',
        () {
          const codes = <String>[
            'api_error',
            'timeout',
            'auth_error',
            'not_found',
            'service_unavailable',
            'connection_refused',
            'network_error',
          ];

          for (final code in codes) {
            expect(
              CrashReportClassifier.suppressionReason(
                SelfHostedException('opaque', code: code),
              ),
              'expected_self_hosted_network_failure',
              reason: code,
            );
          }
        },
      );

      test('leaves unknown self-hosted discriminators reportable', () {
        for (final code in <String?>[null, 'future_provider_code']) {
          expect(
            CrashReportClassifier.suppressionReason(
              SelfHostedException('opaque', code: code),
            ),
            isNull,
            reason: '$code',
          );
        }
      });

      test('falls back to existing text matching after an object miss', () {
        expect(
          CrashReportClassifier.suppressionReason(
            OpenRouterException(
              'Rate limit exceeded',
              code: ApiErrorCode.rateLimit,
            ),
          ),
          'expected_openrouter_failure',
        );
        expect(
          CrashReportClassifier.suppressionReason(
            GeminiException('Google API service error', code: 'api_error'),
          ),
          'expected_gemini_failure',
        );
        expect(
          CrashReportClassifier.suppressionReason(
            OpenAIException('Rate limit exceeded', code: 'rate_limit'),
          ),
          isNull,
        );
      });

      test('does not suppress OpenAI provider codes', () {
        const openAiCodes = <String>[
          'auth_error',
          'rate_limit',
          'service_unavailable',
          'timeout',
          'network_error',
          'api_error',
        ];

        for (final code in openAiCodes) {
          expect(
            CrashReportClassifier.suppressionReason(
              OpenAIException('opaque', code: code),
            ),
            isNull,
            reason: code,
          );
        }
      });
    });

    test('suppresses expected OpenRouter failures', () {
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'OpenRouterException: Rate limit exceeded',
        ]),
        'expected_openrouter_failure',
      );
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'OpenRouterException: Connection interrupted. Please try again.',
        ]),
        'expected_openrouter_failure',
      );
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'OpenRouterException: Upstream error from DeepInfra: all providers '
              'at capacity after 3 attempt(s): provider unavailable',
        ]),
        'expected_openrouter_failure',
      );
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'OpenRouterException: Provider returned error',
        ]),
        'expected_openrouter_failure',
      );
    });

    test('suppresses expected Gemini failures only', () {
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'GeminiException: Network error: null (code: network_error)',
        ]),
        'expected_gemini_failure',
      );
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'GeminiException: invalid response format (code: api_error)',
        ]),
        isNull,
      );
    });

    test('suppresses transient auth network failures', () {
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'AuthRetryableFetchException(message: ClientException with '
              "SocketException: Failed host lookup: 'example.supabase.co')",
        ]),
        'transient_supabase_auth_network_error',
      );
    });

    test('suppresses expected auth session failures', () {
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'AuthApiException(message: Invalid Refresh Token: Already Used, '
              'statusCode: 400, code: refresh_token_already_used)',
        ]),
        'expected_supabase_auth_session_failure',
      );
    });

    test('suppresses expected self-hosted provider failures', () {
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'SelfHostedException: Request failed (code=api_error)',
        ]),
        'expected_self_hosted_network_failure',
      );
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'SelfHostedException: Response timed out. '
              'The model may be loading or the server is too slow. '
              '(code=timeout)',
        ]),
        'expected_self_hosted_network_failure',
      );
    });

    test('suppresses duplicate picker noise', () {
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'PlatformException(already_active, Image picker is already active)',
        ]),
        'duplicate_image_picker_request',
      );
    });

    test('suppresses Android system-server death reports', () {
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'Exception android.os.DeadSystemRuntimeException: '
              'android.os.DeadSystemException',
          'at android.app.ActivityClient.onBackPressed(ActivityClient.java:658)',
        ]),
        'android_system_server_died',
      );
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'android.os.DeadSystemException',
        ]),
        'android_system_server_died',
      );
    });

    test('does not suppress real framework or native crashes', () {
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'TypeError: Null check operator used on a null value',
        ]),
        isNull,
      );
      expect(
        CrashReportClassifier.suppressionReasonForTexts([
          'ApplicationNotResponding: ANR',
        ]),
        isNull,
      );
    });
  });
}
