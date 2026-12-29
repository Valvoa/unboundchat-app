// SPDX-License-Identifier: MIT
part of 'google_drive_provider.dart';

/// HTTP client that adds Google auth headers to requests and auto-refreshes tokens
///
/// This client handles 401 errors by refreshing the token and retrying once.
/// This prevents auth popups from appearing on every API call when tokens expire.
@visibleForTesting
class GoogleDriveRefreshingAuthClient extends http.BaseClient {
  Map<String, String> _headers;
  final GoogleAuthorizationClient _authClient;
  final List<String> _scopes;
  final http.Client _client;
  bool _isRefreshing = false;
  final Duration _transportStallTimeout;

  GoogleDriveRefreshingAuthClient(
    this._headers,
    this._authClient,
    this._scopes,
    int _, {
    @visibleForTesting http.Client? client,
    @visibleForTesting
    Duration transportStallTimeout = backupTransportStallTimeout,
  }) : _client = client ?? http.Client(),
       _transportStallTimeout = transportStallTimeout {
    if (transportStallTimeout <= Duration.zero) {
      throw ArgumentError.value(
        transportStallTimeout,
        'transportStallTimeout',
        'must be positive',
      );
    }
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // Add current auth headers
    request.headers.addAll(_headers);
    final captureGuard = BackupStallGuard(_transportStallTimeout);
    final replayable = await captureGuard.run(
      _ReplayableRequest.capture(
        BackupProgressRequest(request, captureGuard.touch),
      ),
    );

    final response = await sendBackupRequest(
      _client,
      replayable.build(),
      _transportStallTimeout,
    );

    // If we get 401 Unauthorized, try to refresh token and retry
    if (response.statusCode == 401 && !_isRefreshing) {
      AppLogger.instance.event(
        LogEvents.backupProviderTokenRefreshStarted,
        fields: {
          'provider': LogValue.name(CloudProviderType.googleDrive),
          'statusCode': LogValue.number(response.statusCode),
        },
      );
      _isRefreshing = true;
      try {
        // Try silent refresh first
        final newHeaders = await classifiedTransportStep<Map<String, String>?>(
          _authClient.authorizationHeaders(_scopes, promptIfNecessary: false),
          within: _transportStallTimeout,
          outcome: BackupErrorType.cloudAuthOutcomeUnknown,
        );

        if (newHeaders != null) {
          AppLogger.instance.event(
            LogEvents.backupProviderTokenRefreshOk,
            fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
          );
          _headers = newHeaders;

          await response.stream.drain<void>();
          return await sendBackupRequest(
            _client,
            replayable.build(headers: _headers),
            _transportStallTimeout,
          );
        } else {
          AppLogger.instance.event(
            LogEvents.backupProviderTokenRefreshDegraded,
            fields: {
              'provider': LogValue.name(CloudProviderType.googleDrive),
              'reason': LogValue.token('headers_missing'),
            },
          );
        }
      } on TimeoutException {
        rethrow;
      } catch (e) {
        if (e is BackupException &&
            e.type == BackupErrorType.cloudAuthOutcomeUnknown) {
          rethrow;
        }
        AppLogger.instance.event(
          LogEvents.backupProviderTokenRefreshFailed,
          fields: {'provider': LogValue.name(CloudProviderType.googleDrive)},
          error: e,
          localErrorDetail: true,
        );
      } finally {
        _isRefreshing = false;
      }
    }

    return response;
  }

  @override
  void close() {
    _client.close();
  }
}

class _ReplayableRequest {
  final String method;
  final Uri url;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
  final bool followRedirects;
  final int maxRedirects;
  final bool persistentConnection;

  const _ReplayableRequest({
    required this.method,
    required this.url,
    required this.headers,
    required this.bodyBytes,
    required this.followRedirects,
    required this.maxRedirects,
    required this.persistentConnection,
  });

  static Future<_ReplayableRequest> capture(http.BaseRequest request) async {
    final bytes = await request.finalize().toBytes();
    return _ReplayableRequest(
      method: request.method,
      url: request.url,
      headers: Map<String, String>.from(request.headers),
      bodyBytes: Uint8List.fromList(bytes),
      followRedirects: request.followRedirects,
      maxRedirects: request.maxRedirects,
      persistentConnection: request.persistentConnection,
    );
  }

  http.Request build({Map<String, String> headers = const {}}) {
    return http.Request(method, url)
      ..followRedirects = followRedirects
      ..maxRedirects = maxRedirects
      ..persistentConnection = persistentConnection
      ..headers.addAll(this.headers)
      ..headers.addAll(headers)
      ..bodyBytes = bodyBytes;
  }
}
