// SPDX-License-Identifier: MIT
import 'openrouter/openrouter_errors.dart';
import 'provider_api_key.dart';

/// Keeps OpenRouter's authentication fault at the credential-loading boundary.
ProviderApiKey loadOpenRouterApiKey(
  String raw, {
  bool storedCredential = false,
}) => ProviderApiKey.load(
  raw,
  provider: 'openrouter',
  storedCredential: storedCredential,
  invalidKey: () => OpenRouterException('Invalid API key', code: 'auth_error'),
);
