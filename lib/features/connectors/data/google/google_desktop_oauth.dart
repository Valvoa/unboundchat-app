// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:googleapis_auth/googleapis_auth.dart';
import 'package:http/http.dart' as http;

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import 'google_connector_auth_models.dart';

/// One original Desktop-app OAuth response and its verified provider identity.
final class GoogleDesktopGrant {
  const GoogleDesktopGrant(this.credentials, this.id, this.email, this.name);
  final AccessCredentials credentials;
  final String id;
  final String email;
  final String? name;
}

/// Google explicitly refused the saved grant's passive refresh (HTTP 400
/// `invalid_grant`). Other `notConnected` causes keep the base type.
final class GoogleDesktopGrantRefusedException
    extends GoogleConnectorAuthException {
  const GoogleDesktopGrantRefusedException()
    : super(type: GoogleConnectorAuthErrorType.notConnected);
}

/// Owns the temporary listener and token transport for desktop authorization.
///
/// The Google Desktop-app client is public. This flow never uses the Supabase
/// Web client or embeds a client secret. Consent uses the system browser.
final class GoogleDesktopOAuth {
  GoogleDesktopOAuth({
    required this.clientId,
    required this.openBrowser,
    http.Client Function()? httpClientFactory,
    this.deadline = const Duration(minutes: 5),
  }) : _httpClientFactory = httpClientFactory ?? http.Client.new;

  final String clientId;
  final Future<bool> Function(Uri) openBrowser;
  final http.Client Function() _httpClientFactory;
  final Duration deadline;
  static final _tokenUri = Uri.https('oauth2.googleapis.com', '/token');
  static final _identityUri = Uri.https(
    'openidconnect.googleapis.com',
    '/v1/userinfo',
  );

  /// Acquires one original PKCE response with a finite owned callback.
  Future<GoogleDesktopGrant> authorize(
    List<String> scopes, {
    Future<void>? cancellation,
  }) => _owned((owner) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    owner.server = server;
    owner.requireCurrent();
    final state = _nonce();
    final verifier = _nonce(64);
    final path = '/oauth2/${_nonce()}';
    final callback = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: path,
    );
    final code = Completer<String>();
    owner.callback = code;
    owner.subscription = server.listen(
      (request) {
        // Unrelated requests do not consume the one admitted authorization.
        final query = request.uri.queryParametersAll;
        final valid =
            !owner.cancelled &&
            !code.isCompleted &&
            request.method == 'GET' &&
            request.uri.path == path &&
            request.headers.value(HttpHeaders.hostHeader) ==
                callback.authority &&
            request.connectionInfo?.remoteAddress.address == '127.0.0.1' &&
            query['state']?.length == 1 &&
            query['state']!.single == state &&
            ((query['code']?.length == 1 &&
                    query['code']!.single.isNotEmpty &&
                    query['error'] == null) ||
                (query['error']?.length == 1 && query['code'] == null));
        request.response
          ..statusCode = valid ? HttpStatus.ok : HttpStatus.badRequest
          ..headers.set(
            HttpHeaders.contentTypeHeader,
            'text/plain; charset=utf-8',
          )
          ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
          ..write(valid ? 'UnboundChat' : '');
        // Response close is owned by server.close(force:true) in the final join.
        unawaited(
          request.response.close().then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {
              AppLogger.instance.event(
                LogEvents.uiAsyncDependencyDegraded,
                fields: {
                  'entityKind': LogValue.token('google_desktop_oauth'),
                  'errorRuntimeType': LogValue.errorType(error),
                  'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
                },
                error: error,
              );

              if (!code.isCompleted && valid) {
                code.completeError(
                  _failure(GoogleConnectorAuthErrorType.transientNetwork),
                );
              }
            },
          ),
        );
        if (!valid) return;
        if (query['error'] != null) {
          code.completeError(
            _failure(
              query['error']!.single == 'access_denied'
                  ? GoogleConnectorAuthErrorType.userCancelled
                  : GoogleConnectorAuthErrorType.providerError,
            ),
          );
        } else {
          code.complete(query['code']!.single);
        }
      },
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          LogEvents.uiAsyncDependencyDegraded,
          fields: {
            'entityKind': LogValue.token('google_desktop_oauth'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );

        if (!code.isCompleted) {
          code.completeError(
            _failure(GoogleConnectorAuthErrorType.transientNetwork),
          );
        }
      },
    );
    // Observe the callback before invoking the browser: a fast redirect may
    // arrive before the platform acknowledges its launch.
    final observedCode = code.future;
    unawaited(
      observedCode.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            LogEvents.uiAsyncDependencyDegraded,
            fields: {
              'entityKind': LogValue.token('google_desktop_oauth'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
            error: error,
          );
        },
      ),
    );
    final consent = Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
      'client_id': clientId,
      'redirect_uri': callback.toString(),
      'response_type': 'code',
      'scope': {...scopes, 'openid', 'email', 'profile'}.join(' '),
      'state': state,
      'code_challenge_method': 'S256',
      'code_challenge': base64Url
          .encode(sha256.convert(ascii.encode(verifier)).bytes)
          .replaceAll('=', ''),
      'access_type': 'offline',
      'prompt': 'consent',
    });
    final launched = await owner.readAcknowledgement(openBrowser(consent));
    if (!launched) throw _failure(GoogleConnectorAuthErrorType.authUnavailable);
    final originalCode = await observedCode;
    owner.requireCurrent();
    final token = await _json(
      owner,
      http.Request('POST', _tokenUri)
        ..bodyFields = {
          'client_id': clientId,
          'code': originalCode,
          'code_verifier': verifier,
          'grant_type': 'authorization_code',
          'redirect_uri': callback.toString(),
        },
    );
    final credentials = _credentials(token);
    if (!credentials.scopes.toSet().containsAll(scopes)) {
      throw GoogleConnectorConsentException.partialGrant(
        requiredScopes: scopes,
        missingScopes: scopes
            .where((scope) => !credentials.scopes.contains(scope))
            .toList(),
      );
    }
    final identity = await _json(
      owner,
      http.Request('GET', _identityUri)
        ..headers['Authorization'] = 'Bearer ${credentials.accessToken.data}',
    );
    final id = identity['sub'];
    final email = identity['email'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 255 ||
        email is! String ||
        email.isEmpty ||
        email.length > 254 ||
        identity['email_verified'] != true) {
      throw _failure(GoogleConnectorAuthErrorType.providerError);
    }
    owner.requireCurrent();
    return GoogleDesktopGrant(
      AccessCredentials(
        credentials.accessToken,
        credentials.refreshToken,
        List.unmodifiable(scopes),
        idToken: credentials.idToken,
      ),
      id,
      email,
      identity['name'] as String?,
    );
  }, cancellation: cancellation);

  /// Passive refresh has no listener and cannot launch OAuth UI.
  Future<AccessCredentials> refresh(
    AccessCredentials old, {
    Future<void>? cancellation,
  }) => _owned((owner) async {
    final refreshToken = old.refreshToken;
    if (refreshToken == null || refreshToken.isEmpty) {
      throw _failure(GoogleConnectorAuthErrorType.notConnected);
    }
    final token = await _json(
      owner,
      http.Request('POST', _tokenUri)
        ..bodyFields = {
          'client_id': clientId,
          'refresh_token': refreshToken,
          'grant_type': 'refresh_token',
        },
      refreshGrant: true,
    );
    return _credentials(token, previous: old);
  }, cancellation: cancellation);

  /// Revokes the captured Google grant without opening authorization UI.
  Future<void> revoke(
    AccessCredentials credentials, {
    Future<void>? cancellation,
  }) => _owned((owner) async {
    await _json(
      owner,
      http.Request('POST', Uri.https('oauth2.googleapis.com', '/revoke'))
        ..bodyFields = {
          'token': credentials.refreshToken ?? credentials.accessToken.data,
        },
      emptyResponse: true,
    );
  }, cancellation: cancellation);

  Future<T> _owned<T>(
    Future<T> Function(_DesktopOAuthOwner) action, {
    Future<void>? cancellation,
  }) async {
    if (!RegExp(
      r'^[0-9]+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com$',
    ).hasMatch(clientId)) {
      throw _failure(GoogleConnectorAuthErrorType.authUnavailable);
    }
    final owner = _DesktopOAuthOwner(_httpClientFactory());
    final timer = Timer(deadline, () => owner.cancel(timedOut: true));
    if (cancellation != null) {
      unawaited(cancellation.then((_) => owner.cancel()));
    }
    try {
      return await action(owner);
    } on GoogleConnectorAuthException {
      rethrow;
    } catch (error) {
      if (owner.cancelled) {
        throw _failure(
          owner.timedOut
              ? GoogleConnectorAuthErrorType.transientNetwork
              : GoogleConnectorAuthErrorType.userCancelled,
        );
      }
      if (error is MissingPluginException || error is PlatformException) {
        throw _failure(GoogleConnectorAuthErrorType.authUnavailable);
      }
      if (error is SocketException ||
          error is http.ClientException ||
          error is TimeoutException) {
        throw _failure(GoogleConnectorAuthErrorType.transientNetwork);
      }
      // Provider response bodies and codes never escape this boundary.
      throw _failure(GoogleConnectorAuthErrorType.providerError);
    } finally {
      timer.cancel();
      await owner.close();
    }
  }

  Future<Map<String, dynamic>> _json(
    _DesktopOAuthOwner owner,
    http.Request request, {
    bool emptyResponse = false,
    bool refreshGrant = false,
  }) async {
    owner.requireCurrent();
    request.followRedirects = false;
    final response = await owner.client.send(request);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      owner.requireCurrent();
      if (chunk.length > 64 * 1024 - bytes.length) {
        throw _failure(GoogleConnectorAuthErrorType.providerError);
      }
      bytes.add(chunk);
    }
    owner.requireCurrent();
    if (response.statusCode != 200) {
      if (response.statusCode >= 500 || response.statusCode == 429) {
        throw _failure(GoogleConnectorAuthErrorType.transientNetwork);
      }
      final body = jsonDecode(utf8.decode(bytes.takeBytes()));
      final category = body is Map<String, dynamic> && body['error'] is String
          ? body['error'] as String
          : null;
      if (refreshGrant &&
          response.statusCode == 400 &&
          category == 'invalid_grant') {
        throw const GoogleDesktopGrantRefusedException();
      }
      throw _failure(
        response.statusCode >= 500 || response.statusCode == 429
            ? GoogleConnectorAuthErrorType.transientNetwork
            : switch (category) {
                'invalid_client' || 'unauthorized_client' =>
                  GoogleConnectorAuthErrorType.authUnavailable,
                'invalid_grant' => GoogleConnectorAuthErrorType.notConnected,
                'access_denied' => GoogleConnectorAuthErrorType.userCancelled,
                'invalid_scope' => GoogleConnectorAuthErrorType.scopeMissing,
                _ =>
                  response.statusCode == 401
                      ? GoogleConnectorAuthErrorType.notConnected
                      : GoogleConnectorAuthErrorType.providerError,
              },
      );
    }
    if (emptyResponse) return const {};
    final decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (decoded is! Map<String, dynamic>) {
      throw _failure(GoogleConnectorAuthErrorType.providerError);
    }
    return decoded;
  }

  AccessCredentials _credentials(
    Map<String, dynamic> json, {
    AccessCredentials? previous,
  }) {
    final access = json['access_token'];
    final expiry = json['expires_in'];
    final scopes = json['scope'];
    final refresh = json['refresh_token'] ?? previous?.refreshToken;
    if (access is! String ||
        access.isEmpty ||
        json['token_type'] != 'Bearer' ||
        expiry is! int ||
        expiry <= 0 ||
        expiry > 86400 ||
        (scopes is! String && previous == null) ||
        refresh is! String ||
        refresh.isEmpty) {
      throw _failure(GoogleConnectorAuthErrorType.providerError);
    }
    return AccessCredentials(
      AccessToken(
        'Bearer',
        access,
        DateTime.now().toUtc().add(Duration(seconds: expiry)),
      ),
      refresh,
      scopes is String
          ? scopes.split(' ').where((s) => s.isNotEmpty).toList()
          : previous!.scopes,
    );
  }
}

String _nonce([int count = 32]) {
  final random = Random.secure();
  return base64Url
      .encode(List.generate(count, (_) => random.nextInt(256)))
      .replaceAll('=', '');
}

GoogleConnectorAuthException _failure(GoogleConnectorAuthErrorType type) =>
    GoogleConnectorAuthException(type: type);

final class _DesktopOAuthOwner {
  _DesktopOAuthOwner(this.client);
  final http.Client client;
  HttpServer? server;
  StreamSubscription<HttpRequest>? subscription;
  Completer<String>? callback;
  final _cancelled = Completer<void>();
  bool cancelled = false;
  bool timedOut = false;
  Future<void>? _serverClose;

  void requireCurrent() {
    if (cancelled) {
      throw _failure(
        timedOut
            ? GoogleConnectorAuthErrorType.transientNetwork
            : GoogleConnectorAuthErrorType.userCancelled,
      );
    }
  }

  Future<bool> readAcknowledgement(Future<bool> acknowledgement) => Future.any([
    acknowledgement,
    _cancelled.future.then<bool>((_) {
      requireCurrent();
      return false;
    }),
  ]);

  void cancel({bool timedOut = false}) {
    if (cancelled) return;
    cancelled = true;
    this.timedOut = timedOut;
    client.close();
    _serverClose = server?.close(force: true).then<void>((_) {});
    final pending = callback;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(
        _failure(
          timedOut
              ? GoogleConnectorAuthErrorType.transientNetwork
              : GoogleConnectorAuthErrorType.userCancelled,
        ),
      );
    }
    _cancelled.complete();
  }

  Future<void> close() async {
    client.close();
    await (_serverClose ?? server?.close(force: true));
    await subscription?.cancel();
  }
}
