// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

/// Narrow access to the existing root-owned account-replacement continuation.
/// Implementations retain the lease, cancellation and provider response fences.
abstract interface class SyncSignInOperation {
  Stopwatch get clock;
  Future<void> get cancellation;
  bool isCurrent();
  void cancel();
  void beginProviderResponse();
  Future<void> awaitPrePromptInitialization(Future<void> initialization);
  void bindSession(Session session);
  void expectSignedOut();
  void bindSignedOut(Session departing);
  set ownsCallback(bool value);
  set callbackOriginStateFence(bool Function()? value);
  set ownedCallbackFailed(bool value);
  set ownedCallbackEffectsJoined(bool value);
}
