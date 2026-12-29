// SPDX-License-Identifier: MIT
import 'package:http/http.dart' as http;

/// Public-key transport policy during the legacy Supabase key transition.
final class SupabasePublicKey {
  SupabasePublicKey(this.value)
    : isPublishable = value.startsWith('sb_publishable_');

  final String value;
  final bool isPublishable;

  Map<String, String> headers({bool legacyApikey = false, String? userJwt}) => {
    if (isPublishable || legacyApikey) 'apikey': value,
    if (userJwt != null || !isPublishable)
      'Authorization': 'Bearer ${userJwt ?? value}',
  };
}

/// Normalizes the pinned SDK's sessionless API-key Bearer at HTTP dispatch.
final class SupabasePublicKeyClient extends http.BaseClient {
  SupabasePublicKeyClient(this.key, [this._inner]);

  final SupabasePublicKey key;
  final http.Client? _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    // Match only the SDK's fallback, never a signed-in user's authority.
    if (key.isPublishable &&
        request.headers['Authorization'] == 'Bearer ${key.value}') {
      request.headers.remove('Authorization');
    }
    // BaseRequest.send owns and closes its default client after consumption.
    // Supabase does not dispose an injected client, so do not allocate a
    // persistent default client here. Supplied clients retain caller ownership.
    return _inner?.send(request) ?? request.send();
  }

  @override
  void close() => _inner?.close();

  void Function(Uri url, Object? body, http.Response answer)? _postAnswers;

  /// Installs the single reader of complete POST answers. The reader only
  /// reads: the request and the answer object reach the caller unchanged.
  void observePostAnswers(
    void Function(Uri url, Object? body, http.Response answer) reader,
  ) {
    if (_postAnswers != null) {
      throw StateError('POST answers already have a reader');
    }
    _postAnswers = reader;
  }

  @override
  Future<http.Response> post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    // Inherits `Encoding?` from BaseClient.post.
    encoding,
  }) async {
    final answer = await super.post(
      url,
      headers: headers,
      body: body,
      encoding: encoding,
    );
    _postAnswers?.call(url, body, answer);
    return answer;
  }
}
