// SPDX-License-Identifier: MIT
import '../../../../services/storage/secure_storage_service.dart';

/// Represents an API key configuration
class ApiKey {
  final ApiProvider provider;
  final DateTime addedAt;
  final bool isValid;
  final String? lastError;

  const ApiKey({
    required this.provider,
    required this.addedAt,
    this.isValid = true,
    this.lastError,
  });

  ApiKey copyWith({
    ApiProvider? provider,
    DateTime? addedAt,
    bool? isValid,
    String? lastError,
  }) {
    return ApiKey(
      provider: provider ?? this.provider,
      addedAt: addedAt ?? this.addedAt,
      isValid: isValid ?? this.isValid,
      lastError: lastError ?? this.lastError,
    );
  }
}

// Whitespace (including line breaks and no-break spaces) plus the zero-width
// characters that copying from web pages and chat apps tends to add.
const _invisible = r'[\s\u0085\u180E\u200B-\u200D\u2060\uFEFF]';
final _surroundingInvisible = RegExp('^$_invisible+|$_invisible+\$');

/// A pasted key without the invisible characters around it.
String normalizeApiKeyInput(String raw) =>
    raw.replaceAll(_surroundingInvisible, '');

/// Provider keys are printable ASCII tokens. Anything else is not a key, and
/// dart:io refuses it in an HTTP header with a FormatException.
bool isHeaderSafeApiKey(String key) =>
    key.isNotEmpty && key.codeUnits.every((unit) => unit > 0x20 && unit < 0x7F);

/// Result of API key validation
sealed class ApiKeyValidationResult {
  const ApiKeyValidationResult();
}

class ApiKeyValid extends ApiKeyValidationResult {
  const ApiKeyValid();
}

class ApiKeyInvalid extends ApiKeyValidationResult {
  final String message;
  const ApiKeyInvalid(this.message);
}

/// The provider refused to run the key check, so the key was not judged.
class ApiKeyCheckRefused extends ApiKeyInvalid {
  const ApiKeyCheckRefused(super.message);
}

class ApiKeyValidationError extends ApiKeyValidationResult {
  final String message;
  const ApiKeyValidationError(this.message);
}
