// SPDX-License-Identifier: MIT
import '../../core/errors/exceptions.dart';
import '../../features/settings/domain/entities/api_key.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Cleans a credential when it enters a client, before building any request.
/// Never retain the rejected value in an exception or diagnostic.
String normalizeProviderApiKey(
  String raw, {
  required String provider,
  required Exception Function() invalidKey,
}) {
  final key = normalizeApiKeyInput(raw);
  if (!isHeaderSafeApiKey(key)) {
    final failure = invalidKey();
    AppLogger.instance.event(
      LogEvents.apiProviderFailed,
      fields: {
        'provider': LogValue.token(provider),
        'phase': LogValue.token('key_load'),
        'reason': LogValue.token('key_invalid_characters'),
        'errorRuntimeType': LogValue.errorType(failure),
        'errorCode': LogValue.errorCode(
          AppErrorCode.providerAuthenticationFailed,
        ),
      },
    );
    throw failure;
  }
  return key;
}

/// A configured credential can be invalid without making its provider fail to
/// build. Keep only the sanitized fault; the rejected input is never retained.
class ProviderApiKey {
  const ProviderApiKey.absent() : headerValue = '', _failure = null;
  const ProviderApiKey._(this.headerValue, this._failure);

  factory ProviderApiKey.load(
    String raw, {
    required String provider,
    required Exception Function() invalidKey,
    bool storedCredential = false,
  }) {
    try {
      return ProviderApiKey._(
        normalizeProviderApiKey(
          raw,
          provider: provider,
          invalidKey: invalidKey,
        ),
        null,
      );
      // The normalizer owns the single content-free key-load diagnostic.
    } on Exception catch (error) {
      if (!storedCredential) rethrow;
      return ProviderApiKey._('', error);
    }
  }

  final String headerValue;
  final Exception? _failure;

  void requireValid() {
    if (_failure case final failure?) throw failure;
  }
}
