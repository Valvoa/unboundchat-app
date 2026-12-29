// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'backend_build_profile.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderException;
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

/// The backend client of this build. The only place that decides it.
///
/// A build with a backend always gets the initialized Supabase singleton, and
/// still throws when it is read before initialization. A build without one gets
/// a client that is signed out for good and answers every request locally, so
/// the services that keep local chats in sync need no second code path.
SupabaseClient backendClient() =>
    // A started client always wins: tests start one without a build profile.
    BackendBuildProfile.selected.isConfigured || _supabaseInitialized
    ? Supabase.instance.client
    : _noBackendClient;

bool get _supabaseInitialized {
  try {
    return Supabase.instance.isInitialized;
  } on AssertionError {
    return false;
  }
}

final SupabaseClient _noBackendClient = SupabaseClient(
  'http://not-configured.invalid',
  'not-configured',
  authOptions: const AuthClientOptions(autoRefreshToken: false),
  httpClient: _NoBackendHttpClient(),
  realtimeClientOptions: RealtimeClientOptions(
    transport: (_, _) => throw StateError('Backend not configured'),
  ),
  // One refused attempt is enough: a channel never comes back for another.
)..realtime.reconnectAfterMs = ((_) => const Duration(days: 365).inMilliseconds);

/// Refuses for good: no socket, no name lookup, and 410 because the client
/// library retries every answer from 500 up.
final class _NoBackendHttpClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(
        Stream.value(utf8.encode('{"message":"Backend not configured"}')),
        410,
        request: request,
        headers: const {'content-type': 'application/json'},
      );
}

/// Whether the Supabase singleton is ready for providers that require a client.
final supabaseReadyProvider = Provider<bool>(
  (ref) => BackendBuildProfile.selected.isConfigured && _supabaseInitialized,
);

/// Shared access to [backendClient].
final supabaseClientProvider = Provider<SupabaseClient>(
  (ref) => backendClient(),
);

/// Supabase auth changes used to keep synchronous user reads reactive.
final supabaseAuthStateProvider = StreamProvider<AuthState>((ref) {
  if (!BackendBuildProfile.selected.isConfigured) return const Stream.empty();
  return ref.watch(supabaseClientProvider).auth.onAuthStateChange;
});

/// The current Supabase user, or null before Supabase is initialized.
final currentUserProvider = Provider<User?>((ref) {
  if (!BackendBuildProfile.selected.isConfigured) return null;
  try {
    final client = ref.watch(supabaseClientProvider);
    ref.watch(supabaseAuthStateProvider);
    return client.auth.currentUser;
  } catch (error) {
    if (error is AssertionError ||
        (error is ProviderException && error.exception is AssertionError)) {
      return null;
    }
    rethrow;
  }
});
