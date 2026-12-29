// SPDX-License-Identifier: MIT
/// A continuation lost its exact account/session authority. This is a refusal,
/// not a provider failure, and must never authorize retrying an issued exchange.
class SyncAuthContextChanged implements Exception {
  const SyncAuthContextChanged();
}
