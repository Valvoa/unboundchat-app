// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_error_mapper.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';

class _FakeErrorDetail {
  _FakeErrorDetail(this.reason);
  final String? reason;
}

class _FakeGoogleApiError {
  _FakeGoogleApiError({this.status, this.message, this.errors = const []});
  final int? status;
  final String? message;
  final List<_FakeErrorDetail> errors;
}

void main() {
  group('mapGoogleApiError', () {
    test('403 + accessNotConfigured reason maps to apiDisabled', () {
      final result = mapGoogleApiError(
        _FakeGoogleApiError(
          status: 403,
          errors: [_FakeErrorDetail('accessNotConfigured')],
        ),
      );

      expect(result.type, ConnectorMetadataSyncErrorType.apiDisabled);
      expect(result.status, 403);
      expect(result.reason, 'accessNotConfigured');
    });

    test('403 + insufficientPermissions reason maps to permissionDenied', () {
      final result = mapGoogleApiError(
        _FakeGoogleApiError(
          status: 403,
          errors: [_FakeErrorDetail('insufficientPermissions')],
        ),
      );

      expect(result.type, ConnectorMetadataSyncErrorType.permissionDenied);
      expect(result.status, 403);
      expect(result.reason, 'insufficientPermissions');
    });

    test(
      '403 with no reason but a disabled-API message maps to apiDisabled',
      () {
        final result = mapGoogleApiError(
          _FakeGoogleApiError(
            status: 403,
            message:
                'People API has not been used in project 12345 before or '
                'it is disabled.',
          ),
        );

        expect(result.type, ConnectorMetadataSyncErrorType.apiDisabled);
        expect(result.status, 403);
      },
    );

    test('403 with no reason and no message maps to permissionDenied', () {
      final result = mapGoogleApiError(_FakeGoogleApiError(status: 403));

      expect(result.type, ConnectorMetadataSyncErrorType.permissionDenied);
      expect(result.status, 403);
      expect(result.reason, isNull);
    });

    test('status 429 maps to rateLimited', () {
      final result = mapGoogleApiError(_FakeGoogleApiError(status: 429));

      expect(result.type, ConnectorMetadataSyncErrorType.rateLimited);
      expect(result.status, 429);
    });

    test('rateLimitExceeded reason without a status maps to rateLimited', () {
      final result = mapGoogleApiError(
        _FakeGoogleApiError(errors: [_FakeErrorDetail('rateLimitExceeded')]),
      );

      expect(result.type, ConnectorMetadataSyncErrorType.rateLimited);
      expect(result.status, isNull);
    });

    test('alternate reason casing still maps to the same error type', () {
      const reason = 'RATELIMITEXCEEDED';
      final result = mapGoogleApiError(
        _FakeGoogleApiError(errors: [_FakeErrorDetail('  $reason  ')]),
      );

      expect(result.type, ConnectorMetadataSyncErrorType.rateLimited);
      expect(result.reason == reason, isTrue);
      expect(
        result.fields['reason']?.encoded == 'other',
        isTrue,
        reason: 'alternate casings must carry other',
      );
    });

    test('status 401 maps to authUnavailable', () {
      final result = mapGoogleApiError(_FakeGoogleApiError(status: 401));

      expect(result.type, ConnectorMetadataSyncErrorType.authUnavailable);
      expect(result.status, 401);
    });

    test('status 500 maps to providerError with the status preserved', () {
      final result = mapGoogleApiError(_FakeGoogleApiError(status: 500));

      expect(result.type, ConnectorMetadataSyncErrorType.providerError);
      expect(result.status, 500);
    });

    test('TimeoutException maps to transientNetwork', () {
      final result = mapGoogleApiError(TimeoutException('too slow'));

      expect(result.type, ConnectorMetadataSyncErrorType.transientNetwork);
    });

    test('http.ClientException maps to transientNetwork', () {
      final result = mapGoogleApiError(http.ClientException('x'));

      expect(result.type, ConnectorMetadataSyncErrorType.transientNetwork);
    });

    test('GoogleConnectorAuthException scopeMissing maps to scopeMissing', () {
      final result = mapGoogleApiError(
        const GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.scopeMissing,
        ),
      );

      expect(result.type, ConnectorMetadataSyncErrorType.scopeMissing);
    });

    test('an existing ConnectorMetadataSyncException passes through '
        'unchanged', () {
      const existing = ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.validation,
        status: 400,
        reason: 'someReason',
      );

      final result = mapGoogleApiError(existing);

      expect(identical(result, existing), isTrue);
    });

    test('a plain Object error maps to providerError with null status and '
        'reason', () {
      final result = mapGoogleApiError(Object());

      expect(result.type, ConnectorMetadataSyncErrorType.providerError);
      expect(result.status, isNull);
      expect(result.reason, isNull);
    });
  });

  group('guardGoogleApiErrors', () {
    test('rethrows ConnectorMetadataSyncCancelled unchanged', () async {
      await expectLater(
        guardGoogleApiErrors<void>(() {
          throw const ConnectorMetadataSyncCancelled();
        }),
        throwsA(isA<ConnectorMetadataSyncCancelled>()),
      );
    });

    test('wraps other errors via mapGoogleApiError', () async {
      await expectLater(
        guardGoogleApiErrors<void>(() {
          throw _FakeGoogleApiError(status: 401);
        }),
        throwsA(
          isA<ConnectorMetadataSyncException>().having(
            (e) => e.type,
            'type',
            ConnectorMetadataSyncErrorType.authUnavailable,
          ),
        ),
      );
    });
  });

  group('sanitizeConnectorErrorReason', () {
    test('rejects values with spaces or newlines', () {
      expect(sanitizeConnectorErrorReason('has space'), isNull);
      expect(sanitizeConnectorErrorReason('has\nnewline'), isNull);
    });

    test('rejects values longer than 64 characters', () {
      final tooLong = 'a' * 65;
      expect(sanitizeConnectorErrorReason(tooLong), isNull);
    });

    test('passes an enum-like token through unchanged', () {
      expect(
        sanitizeConnectorErrorReason('accessNotConfigured'),
        'accessNotConfigured',
      );
    });
  });
}
