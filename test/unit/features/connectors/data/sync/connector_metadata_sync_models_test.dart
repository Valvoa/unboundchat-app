// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';

void main() {
  const knownReasons = {
    'accessNotConfigured': 'access_not_configured',
    'SERVICE_DISABLED': 'service_disabled',
    'insufficientPermissions': 'insufficient_permissions',
    'forbidden': 'forbidden',
    'PERMISSION_DENIED': 'permission_denied',
    'rateLimitExceeded': 'rate_limit_exceeded',
    'userRateLimitExceeded': 'user_rate_limit_exceeded',
    'quotaexceeded': 'quotaexceeded',
    'dailylimitexceeded': 'dailylimitexceeded',
  };

  for (final (index, entry) in knownReasons.entries.indexed) {
    test('preserves the carried encoding for known spelling ${index + 1}', () {
      final error = ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.providerError,
        reason: entry.key,
      );
      expect(error.fields['reason']?.encoded == entry.value, isTrue);
    });
  }

  test('carries other for an unknown provider reason', () {
    const error = ConnectorMetadataSyncException(
      ConnectorMetadataSyncErrorType.providerError,
      reason: 'synthetic_only_reason',
    );
    expect(
      error.fields['reason']?.encoded == 'other',
      isTrue,
      reason: 'unknown provider reasons must carry other',
    );
  });

  test('omits the carried field when there is no reason', () {
    const error = ConnectorMetadataSyncException(
      ConnectorMetadataSyncErrorType.providerError,
    );
    expect(error.fields.containsKey('reason'), isFalse);
  });
}
