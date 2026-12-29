// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Hash an API key to a safe, non-reversible prefix for cost tracking.
///
/// Returns the first 16 characters of the SHA-256 hex digest.
/// This is enough to group costs by key without exposing the key.
/// This persisted cost-bucket key has a different compatibility contract from
/// `LogRef` and must not be unified with it: its 16-character unsalted digest
/// is stored in the cost ledger.
String hashApiKey(String apiKey) {
  final bytes = utf8.encode(apiKey);
  final digest = sha256.convert(bytes);
  return digest.toString().substring(0, 16);
}

/// Groups costs by both provider bucket and API key without storing the key.
///
/// The bucket prefix keeps direct-provider spend distinguishable from the
/// legacy OpenRouter bucket even if the same key text is configured twice.
String hashApiKeyForCostBucket({
  required String bucket,
  required String apiKey,
}) {
  return hashApiKey('$bucket:$apiKey');
}
