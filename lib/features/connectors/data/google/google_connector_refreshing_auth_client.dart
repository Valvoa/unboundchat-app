// SPDX-License-Identifier: MIT
part of 'google_connector_client_factory.dart';

class GoogleConnectorRefreshingAuthClient extends http.BaseClient {
  GoogleConnectorRefreshingAuthClient({
    required GoogleConnectorSignInAdapter authAdapter,
    required Iterable<String> scopes,
    required Map<String, String> headers,
    String? expectedProviderAccountIdHash,
    http.Client? inner,
    bool Function()? isCurrent,
    void Function()? onClose,
    Future<Map<String, String>?> Function(
      Future<Map<String, String>?> Function(),
    )?
    runRefresh,
  }) : _authAdapter = authAdapter,
       _scopes = List.unmodifiable(scopes),
       _expectedProviderAccountIdHash = expectedProviderAccountIdHash,
       _headers = Map.unmodifiable(headers),
       _inner = inner ?? http.Client(),
       _isCurrent = isCurrent,
       _onClose = onClose,
       _runRefresh = runRefresh,
       _authorizationEpoch =
           authAdapter is GoogleConnectorAuthorizationLifecycle
           ? (authAdapter as GoogleConnectorAuthorizationLifecycle)
                 .authorizationEpoch
           : null;

  final GoogleConnectorSignInAdapter _authAdapter;
  final List<String> _scopes;
  final String? _expectedProviderAccountIdHash;
  final http.Client _inner;
  final bool Function()? _isCurrent;
  final void Function()? _onClose;
  final int? _authorizationEpoch;
  final Future<Map<String, String>?> Function(
    Future<Map<String, String>?> Function(),
  )?
  _runRefresh;
  bool _closed = false;
  Map<String, String> _headers;
  Future<Map<String, String>?>? _refreshFuture;

  void _requireCurrent() {
    final adapter = _authAdapter;
    if (_closed ||
        _isCurrent?.call() == false ||
        (adapter is GoogleConnectorAuthorizationLifecycle &&
            (adapter as GoogleConnectorAuthorizationLifecycle)
                    .authorizationEpoch !=
                _authorizationEpoch)) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
    _requireExpectedIdentity(
      _authAdapter.currentIdentity,
      _expectedProviderAccountIdHash,
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    _requireCurrent();
    final prepared = await _prepareReplayableRequest(request);
    _requireCurrent();
    final retryRequest = prepared.retry;
    request = prepared.initial;
    final sentHeaders = _headers;
    request.headers.addAll(sentHeaders);
    final response = await _admitResponse(await _inner.send(request));
    if (response.statusCode != 401) {
      return response;
    }
    if (retryRequest == null ||
        _authAdapter is! GoogleConnectorAuthorizationLifecycle) {
      return GoogleConnectorUnreplayedResponse(
        response,
        prepared.skipReason ??
            GoogleConnectorReplaySkipReason.tokenInvalidationUnavailable,
      );
    }

    await response.stream.drain<void>();
    _requireCurrent();
    // A late 401 for an older token must not invalidate its replacement.
    final refreshedHeaders = identical(sentHeaders, _headers)
        ? await (_refreshFuture ??= _refreshHeaders(sentHeaders))
        : _headers;
    _requireCurrent();
    if (refreshedHeaders == null) {
      return http.StreamedResponse(const Stream.empty(), 401);
    }
    retryRequest.headers.addAll(refreshedHeaders);
    return _admitResponse(await _inner.send(retryRequest));
  }

  Future<http.StreamedResponse> _admitResponse(
    http.StreamedResponse response,
  ) async {
    try {
      _requireCurrent();
      return response;
    } on GoogleConnectorAuthException {
      // Discard only this stale caller's response stream. A response or a
      // transport cancellation does not prove any remote mutation rolled back.
      await StreamIterator<List<int>>(response.stream).cancel();
      rethrow;
    }
  }

  Future<Map<String, String>?> _refreshHeaders(
    Map<String, String> rejectedHeaders,
  ) async {
    try {
      Future<Map<String, String>?> refresh() =>
          _readRefreshedHeaders(rejectedHeaders);
      return await (_runRefresh?.call(refresh) ?? refresh());
    } finally {
      _refreshFuture = null;
    }
  }

  Future<Map<String, String>?> _readRefreshedHeaders(
    Map<String, String> rejectedHeaders,
  ) async {
    _requireCurrent();
    final lifecycle = _authAdapter as GoogleConnectorAuthorizationLifecycle;
    final epoch = lifecycle.authorizationEpoch;
    final authorization = rejectedHeaders.entries
        .where((entry) => entry.key.toLowerCase() == 'authorization')
        .map((entry) => entry.value)
        .firstOrNull;
    if (authorization == null ||
        !authorization.startsWith('Bearer ') ||
        authorization.length <= 7) {
      return null;
    }
    await lifecycle.clearAuthorizationToken(authorization.substring(7));
    _requireCurrent();
    if (lifecycle.authorizationEpoch != epoch) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
    _requireExpectedIdentity(
      _authAdapter.currentIdentity,
      _expectedProviderAccountIdHash,
    );
    final refreshedHeaders = await _authAdapter.authorizationHeaders(
      _scopes,
      promptIfNecessary: false,
      expectedProviderAccountIdHash: _expectedProviderAccountIdHash,
    );
    _requireExpectedIdentity(
      _authAdapter.currentIdentity,
      _expectedProviderAccountIdHash,
    );
    _requireCurrent();
    if (lifecycle.authorizationEpoch != epoch) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
    if (refreshedHeaders != null) {
      _headers = Map.unmodifiable(refreshedHeaders);
    }
    return refreshedHeaders;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _onClose?.call();
    _inner.close();
    super.close();
  }
}

/// Why a 401 was returned without refreshing and sending the body again.
enum GoogleConnectorReplaySkipReason {
  unknownBodyLength,
  bodyTooLarge,
  tokenInvalidationUnavailable,
}

class GoogleConnectorUnreplayedResponse extends http.StreamedResponse {
  GoogleConnectorUnreplayedResponse(
    http.StreamedResponse response,
    this.skipReason,
  ) : super(
        response.stream,
        response.statusCode,
        contentLength: response.contentLength,
        request: response.request,
        headers: response.headers,
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
        reasonPhrase: response.reasonPhrase,
      );

  final GoogleConnectorReplaySkipReason skipReason;
}

const _maxGoogleConnectorReplayBytes = 32 * 1024 * 1024;

class _PreparedGoogleRequest {
  const _PreparedGoogleRequest(this.initial, this.retry, this.skipReason);

  final http.BaseRequest initial;
  final http.BaseRequest? retry;
  final GoogleConnectorReplaySkipReason? skipReason;
}

Future<_PreparedGoogleRequest> _prepareReplayableRequest(
  http.BaseRequest original,
) async {
  if (original is http.Request) {
    if (original.bodyBytes.length > _maxGoogleConnectorReplayBytes) {
      return _PreparedGoogleRequest(
        original,
        null,
        GoogleConnectorReplaySkipReason.bodyTooLarge,
      );
    }
    return _PreparedGoogleRequest(
      original,
      _requestFromBytes(original, original.bodyBytes),
      null,
    );
  }

  final declaredLength =
      original.contentLength ??
      int.tryParse(original.headers['content-length'] ?? '');
  if (declaredLength == null) {
    return _PreparedGoogleRequest(
      original,
      null,
      GoogleConnectorReplaySkipReason.unknownBodyLength,
    );
  }
  if (declaredLength > _maxGoogleConnectorReplayBytes) {
    return _PreparedGoogleRequest(
      original,
      null,
      GoogleConnectorReplaySkipReason.bodyTooLarge,
    );
  }

  // Compact byte buffer: a growable List<int> costs eight bytes per byte.
  final builder = BytesBuilder(copy: false);
  await for (final chunk in original.finalize()) {
    if (chunk.length > declaredLength - builder.length) {
      throw http.ClientException('Google request body exceeds declared length');
    }
    builder.add(chunk);
  }
  final bytes = builder.takeBytes();
  if (bytes.length != declaredLength) {
    throw http.ClientException(
      'Google request body is shorter than declared length',
    );
  }
  return _PreparedGoogleRequest(
    _requestFromBytes(original, bytes),
    _requestFromBytes(original, bytes),
    null,
  );
}

http.StreamedRequest _requestFromBytes(
  http.BaseRequest original,
  List<int> bytes,
) {
  final request = http.StreamedRequest(original.method, original.url)
    ..headers.addAll(original.headers)
    ..contentLength = bytes.length
    ..followRedirects = original.followRedirects
    ..maxRedirects = original.maxRedirects
    ..persistentConnection = original.persistentConnection;
  request.sink.add(bytes);
  unawaited(request.sink.close());
  return request;
}
