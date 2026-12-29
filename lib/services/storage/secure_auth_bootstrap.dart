// SPDX-License-Identifier: MIT
part of 'secure_supabase_auth_storage.dart';

/// Synchronous installation of the observer before the SDK restores auth.
typedef SecureAuthReadyCallback =
    void Function(SupabaseClient client, SecureSupabaseAuthStorage storage);

final _supabaseAuthTransports = Expando<SupabasePublicKeyClient>();
final _supabaseRefreshAnswers = Expando<_SupabaseRefreshAnswers>();

/// Associates the exact client and transport supplied at auth construction.
/// The transport then records each refresh-token answer it carries.
void registerSupabaseAuthTransport(
  SupabaseClient client,
  SupabasePublicKeyClient transport,
) {
  if (_supabaseAuthTransports[client] != null) {
    throw StateError('Secure auth transport is already registered');
  }
  _supabaseAuthTransports[client] = transport;
  if (_supabaseRefreshAnswers[transport] == null) {
    final answers = _SupabaseRefreshAnswers();
    transport.observePostAnswers(answers.record);
    _supabaseRefreshAnswers[transport] = answers;
  }
}

SupabasePublicKeyClient requireSupabaseAuthTransport(SupabaseClient client) =>
    _supabaseAuthTransports[client] ??
    (throw StateError('Secure auth transport is unavailable'));

/// Content-free class of GoTrue's answer to one refresh-token request.
enum SupabaseRefreshAnswer {
  /// 2xx, including a body GoTrue then rejects for a missing session.
  accepted,

  /// 4xx with an allowlisted typed code: the only proof of revocation.
  revoked,

  /// 429 without a revocation code.
  rateLimited,

  /// Another non-2xx answer below 500 with a JSON body.
  rejected,

  /// A non-2xx answer below 500 with an empty or undecodable body.
  unreadable,

  /// 5xx, which GoTrue retries without ending the session.
  unavailable,
}

/// GoTrue codes proving that the refresh token sent is permanently revoked.
const supabaseRefreshRevocationCodes = {
  'refresh_token_not_found',
  'refresh_token_already_used',
};

/// The last answer the registered transport carried for exactly
/// [refreshToken], or null when no refresh of that token passed through it.
SupabaseRefreshAnswer? supabaseRefreshAnswer(
  SupabaseClient client,
  String? refreshToken,
) {
  final transport = _supabaseAuthTransports[client];
  if (transport == null || refreshToken == null) return null;
  return _supabaseRefreshAnswers[transport]?.answerFor(refreshToken);
}

/// Refresh answers keyed by the SHA-256 digest of the refresh token sent.
/// Bounded and in memory only; tokens and digests are never logged.
final class _SupabaseRefreshAnswers {
  static const _capacity = 16;
  // gotrue 2.26.0 reads `code` when the answer's API version header is not
  // before 2024, else `error_code`.
  static final _apiVersion = RegExp(
    r'^2[0-9]{3}-(0[1-9]|1[0-2])-(0[1-9]|1[0-9]|2[0-9]|3[0-1])',
  );
  final _answers = <String, SupabaseRefreshAnswer>{};

  SupabaseRefreshAnswer? answerFor(String refreshToken) =>
      _answers[_digest(refreshToken)];

  void record(Uri url, Object? body, http.Response answer) {
    if (!url.path.endsWith('/auth/v1/token') ||
        url.queryParameters['grant_type'] != 'refresh_token' ||
        body is! String) {
      return;
    }
    final request = _decoded(() => body)?.$1;
    final refreshToken = request is Map ? request['refresh_token'] : null;
    if (refreshToken is! String) return;
    final digest = _digest(refreshToken);
    // A proven revocation stays proven for its token.
    if (_answers[digest] == SupabaseRefreshAnswer.revoked) return;
    _answers.remove(digest);
    _answers[digest] = _classify(answer);
    if (_answers.length > _capacity) _answers.remove(_answers.keys.first);
  }

  static String _digest(String refreshToken) =>
      sha256.convert(utf8.encode(refreshToken)).toString();

  /// Reading never throws into the transport: a body that its content type
  /// cannot decode, or that is not JSON, reads as absent.
  static (Object?,)? _decoded(String Function() text) {
    try {
      final value = text();
      return value.isEmpty ? null : (jsonDecode(value),);
      // log-hygiene: ignore GoTrue reports this answer; the record keeps its class
    } on FormatException {
      return null;
    }
  }

  static SupabaseRefreshAnswer _classify(http.Response answer) {
    final status = answer.statusCode;
    if (status >= 200 && status <= 299) return SupabaseRefreshAnswer.accepted;
    if (status >= 500) return SupabaseRefreshAnswer.unavailable;
    final decoded = _decoded(() => answer.body);
    final data = decoded?.$1;
    final header = answer.headers['x-supabase-api-version'];
    final version = header != null && _apiVersion.hasMatch(header)
        ? DateTime.tryParse('${header}T00:00:00.0Z')
        : null;
    final versioned = version != null && !version.isBefore(DateTime.utc(2024));
    final code = data is Map ? data[versioned ? 'code' : 'error_code'] : null;
    if (status >= 400 &&
        status <= 499 &&
        supabaseRefreshRevocationCodes.contains(code)) {
      return SupabaseRefreshAnswer.revoked;
    }
    if (status == 429) return SupabaseRefreshAnswer.rateLimited;
    return decoded == null
        ? SupabaseRefreshAnswer.unreadable
        : SupabaseRefreshAnswer.rejected;
  }
}

enum SecureAuthBootstrapFailureReason {
  alreadyInitialized,
  lateObserver,
  observerUnavailable,
  initialization,
  observer,
  initializationAndObserver,
  cleanup,
}

/// Retains original failure stacks without exposing provider/session payloads.
final class SecureAuthBootstrapFailure implements Exception {
  SecureAuthBootstrapFailure(
    this.reason, {
    Object? primary,
    StackTrace? primaryStack,
    Object? secondary,
    StackTrace? secondaryStack,
  }) : _primary = primary,
       _primaryStack = primaryStack,
       _secondary = secondary,
       _secondaryStack = secondaryStack;

  final SecureAuthBootstrapFailureReason reason;
  final Object? _primary;
  final StackTrace? _primaryStack;
  final Object? _secondary;
  final StackTrace? _secondaryStack;

  int get failureCount =>
      (_primary == null ? 0 : 1) + (_secondary == null ? 0 : 1);
  bool get preservesFailureStacks =>
      (_primary == null || _primaryStack != null) &&
      (_secondary == null || _secondaryStack != null);

  @override
  String toString() => 'Secure auth bootstrap unavailable (${reason.name})';
}

/// The pinned SDK exposes its public client synchronously before its first
/// local-storage await. Install event observation in that interval; URI and
/// partition admission still belong to the root after startup reconciliation.
Future<SupabaseClient> initializeSecureSupabaseAuth({
  required String url,
  required String publishableKey,
  required SecureSupabaseAuthStorage storage,
  Map<String, String>? headers,
  http.Client? httpClient,
  SecureAuthReadyCallback? onAuthReady,
}) async {
  var alreadyInitialized = false;
  try {
    alreadyInitialized = Supabase.instance.isInitialized;
    // log-hygiene: ignore documented pre-initialization assertion is the public SDK availability probe
  } on AssertionError {
    alreadyInitialized = false;
  }
  if (alreadyInitialized) {
    // The SDK's early-return path cannot prove this supplied store owns its
    // session and shared PKCE verifier. Do not attach to an unknown owner.
    throw SecureAuthBootstrapFailure(
      SecureAuthBootstrapFailureReason.alreadyInitialized,
    );
  }
  final transport = SupabasePublicKeyClient(
    SupabasePublicKey(publishableKey),
    AgentTestConfig.isActive
        ? NetworkSimulator.wrapHttpClient(httpClient)
        : httpClient,
  );
  final initializing = Supabase.initialize(
    url: url,
    publishableKey: publishableKey,
    httpClient: transport,
    realtimeClientOptions: RealtimeClientOptions(
      transport: AgentTestConfig.isActive
          ? NetworkSimulator.instance.realtimeTransport
          : null,
    ),
    headers: headers,
    authOptions: secureSupabaseAuthOptions(
      supabaseUrl: url,
      storage: storage,
      detectSessionInUri: false,
    ),
    // The SDK's debug console listener would print the auth logger's records.
    debug: false,
  );
  SupabaseClient? client;
  Object? observerFailure;
  StackTrace? observerStack;
  try {
    client = Supabase.instance.client;
    registerSupabaseAuthTransport(client, transport);
    onAuthReady?.call(client, storage);
  } catch (error, stackTrace) {
    // The real initialization has already started. Preserve this failure and
    // join that future before returning, even if observer installation throws.
    observerFailure = error;
    observerStack = stackTrace;
  }
  Object? initializationFailure;
  StackTrace? initializationStack;
  try {
    await initializing;
  } catch (error, stackTrace) {
    initializationFailure = error;
    initializationStack = stackTrace;
  }
  if (initializationFailure != null || observerFailure != null) {
    throw SecureAuthBootstrapFailure(
      initializationFailure != null && observerFailure != null
          ? SecureAuthBootstrapFailureReason.initializationAndObserver
          : initializationFailure != null
          ? SecureAuthBootstrapFailureReason.initialization
          : SecureAuthBootstrapFailureReason.observer,
      primary: initializationFailure ?? observerFailure,
      primaryStack: initializationStack ?? observerStack,
      secondary: initializationFailure == null ? null : observerFailure,
      secondaryStack: initializationFailure == null ? null : observerStack,
    );
  }
  if (client == null) {
    throw SecureAuthBootstrapFailure(
      SecureAuthBootstrapFailureReason.observerUnavailable,
    );
  }
  return client;
}
