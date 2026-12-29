// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/failure_diagnosis.dart';
import 'package:unboundchat/services/logging/platform_failure_diagnosis.dart';

void main() {
  setUp(installPlatformFailureClassifier);

  for (final entry in {
    'otp_expired': 'link_expired_or_used',
    'flow_state_expired': 'link_expired',
    'flow_state_not_found': 'link_flow_missing_or_used',
    'bad_code_verifier': 'pkce_verifier_mismatch',
  }.entries) {
    test('callback ${entry.key} retains a precise content-free diagnosis', () {
      expect(
        diagnoseFailure(
          AuthApiException(
            'PRIVATE_CANARY',
            code: entry.key,
            statusCode: '400',
          ),
          fallbackCode: AppErrorCode.deepLinkReceiveFailed,
        ),
        (reason: entry.value, code: AppErrorCode.syncAuthCallbackRejected),
      );
    });
  }

  for (final entry in {
    'fcm_missing_installation_id': 'push_missing_installation_id',
    'fcm_authentication_failed': 'push_authentication_failed',
    'fcm_too_many_registrations': 'push_too_many_registrations',
    'fcm_play_services_missing': 'push_play_services_missing',
    'fcm_play_services_outdated': 'push_play_services_outdated',
    'fcm_play_services_disabled': 'push_play_services_disabled',
    'fcm_play_services_invalid': 'push_play_services_invalid',
    'fcm_play_services_unavailable': 'push_play_services_unavailable',
    'fcm_io_exception': 'push_io_exception',
    'fcm_security_exception': 'push_security_exception',
    'fcm_illegal_argument_exception': 'push_illegal_argument_exception',
    'fcm_illegal_state_exception': 'push_illegal_state_exception',
    'fcm_timeout': 'push_timeout',
  }.entries) {
    test('native sub-code ${entry.key} uses a fixed diagnosis', () {
      final error = PlatformException(
        code: entry.key,
        message: 'PRIVATE_CANARY',
        details: {'credential': 'PRIVATE_CANARY'},
      );
      expect(
        diagnoseFailure(error, fallbackCode: AppErrorCode.e2ePushTokenFailed),
        (
          reason: entry.value,
          code: entry.key == 'fcm_timeout'
              ? AppErrorCode.operationTimedOut
              : AppErrorCode.e2ePushTokenFailed,
        ),
      );
      expect(failureIsTimedOut(error), entry.key == 'fcm_timeout');
    });
  }

  test('unknown native messages, details and code suffixes are ignored', () {
    for (final code in [
      'PRIVATE_CANARY',
      'fcm_authentication_failed PRIVATE_CANARY',
      'fcm_timeout\nPRIVATE_CANARY',
    ]) {
      expect(
        diagnoseFailure(
          PlatformException(
            code: code,
            message: 'SERVICE_NOT_AVAILABLE PRIVATE_CANARY',
            details: {'reason': 'PRIVATE_CANARY'},
          ),
          fallbackCode: AppErrorCode.e2ePushTokenFailed,
        ),
        (reason: 'platform_error', code: AppErrorCode.e2ePushTokenFailed),
      );
    }
  });
}
