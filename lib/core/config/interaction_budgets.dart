// SPDX-License-Identifier: MIT
/// App-wide user-perceived response budgets.
///
/// These are not transport timeouts. Exceeding a budget is a bug to surface
/// and degrade visibly rather than a delay to wait through. Dio transport
/// settings remain in `lib/core/constants/api_constants.dart`.
abstract final class InteractionBudgets {
  // The connector fetches every 15 seconds. Reads need room for that round
  // trip; credential writes also discover helpers and restart stock Hermes.
  static const hermesRead = Duration(seconds: 60);
  static const hermesCredentialsMutation = Duration(seconds: 180);
  static const modelAccessHandoff = Duration(minutes: 5);

  static const storage = Duration(seconds: 6);
  static const provider = Duration(seconds: 8);
  static const network = Duration(seconds: 20);
  static const longOperation = Duration(minutes: 2);
  static const gestureAck = Duration(milliseconds: 120);
  static const gestureProgress = Duration(milliseconds: 600);
  static const retryAfter = Duration(seconds: 30);
  // A definite free-tier admission refusal (HTTP 429) will not clear within
  // [retryAfter]; repeating it only adds refused requests to the proxy.
  static const admissionRefusalRetryAfter = Duration(hours: 4);
}
