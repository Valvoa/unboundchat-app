// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis_auth/googleapis_auth.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_desktop_oauth.dart';

const _desktopClientId = '123-synthetic-desktop.apps.googleusercontent.com';
const _scope = 'https://www.googleapis.com/auth/drive.metadata.readonly';

void main() {
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test(
    'original callback can precede launch acknowledgment; PKCE binds exchange',
    () async {
      final requests = <http.Request>[];
      late Uri consent;
      final transport = _TrackingClient((request) async {
        requests.add(request);
        if (request.url.path == '/token') {
          final fields = request.bodyFields;
          expect(fields['client_id'], _desktopClientId);
          expect(fields.containsKey('client_secret'), isFalse);
          expect(fields['grant_type'], 'authorization_code');
          expect(fields['code'], 'original-code');
          expect(
            fields['redirect_uri'],
            consent.queryParameters['redirect_uri'],
          );
          expect(
            base64Url
                .encode(
                  sha256.convert(ascii.encode(fields['code_verifier']!)).bytes,
                )
                .replaceAll('=', ''),
            consent.queryParameters['code_challenge'],
          );
          return _token();
        }
        expect(
          request.url.toString(),
          'https://openidconnect.googleapis.com/v1/userinfo',
        );
        expect(request.headers['Authorization'], 'Bearer synthetic-access');
        return _identity();
      });
      final oauth = GoogleDesktopOAuth(
        clientId: _desktopClientId,
        httpClientFactory: () => transport,
        openBrowser: (uri) async {
          consent = uri;
          expect(uri.host, 'accounts.google.com');
          expect(uri.queryParameters['code_challenge_method'], 'S256');
          final redirect = Uri.parse(uri.queryParameters['redirect_uri']!);
          expect(redirect.host, '127.0.0.1');
          expect(redirect.port, greaterThan(0));
          expect(redirect.path, startsWith('/oauth2/'));
          await _callback(uri);
          return true;
        },
      );
      final grant = await oauth.authorize([_scope]);
      expect(grant.id, 'google-synthetic-sub');
      expect(grant.credentials.scopes, [_scope]);
      expect(requests, hasLength(2));
      expect(transport.closed, isTrue);
      await _expectRetired(consent);
    },
  );

  test(
    'unrelated path, method, host, state and duplicate code do not consume callback',
    () async {
      late Uri consent;
      final oauth = GoogleDesktopOAuth(
        clientId: _desktopClientId,
        httpClientFactory: () => _TrackingClient(
          (request) async =>
              request.url.path == '/token' ? _token() : _identity(),
        ),
        openBrowser: (uri) async {
          consent = uri;
          final callback = Uri.parse(uri.queryParameters['redirect_uri']!);
          final valid = callback.replace(
            queryParameters: {
              'state': uri.queryParameters['state']!,
              'code': 'original-code',
            },
          );
          final client = http.Client();
          try {
            for (final request in [
              http.Request('GET', valid.replace(path: '/unrelated')),
              http.Request('POST', valid),
              http.Request('GET', valid)
                ..headers['host'] = 'localhost:${callback.port}',
              http.Request(
                'GET',
                valid.replace(queryParameters: {'state': 'wrong', 'code': 'x'}),
              ),
              http.Request(
                'GET',
                valid.replace(query: '${valid.query}&code=duplicate'),
              ),
            ]) {
              final response = await client.send(request);
              expect(response.statusCode, 400);
              await response.stream.drain<void>();
            }
          } finally {
            client.close();
          }
          await _callback(uri);
          return true;
        },
      );
      expect((await oauth.authorize([_scope])).id, 'google-synthetic-sub');
      await _expectRetired(consent);
    },
  );

  test(
    'provider denial settles without exchanging code or exposing description',
    () async {
      late Uri consent;
      final transport = _TrackingClient(
        (_) async => throw StateError('must not exchange'),
      );
      final oauth = GoogleDesktopOAuth(
        clientId: _desktopClientId,
        httpClientFactory: () => transport,
        openBrowser: (uri) async {
          consent = uri;
          await _callback(uri, error: 'access_denied');
          return true;
        },
      );
      await expectLater(
        oauth.authorize([_scope]),
        throwsA(_type(GoogleConnectorAuthErrorType.userCancelled)),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.async_dependency.degraded'),
            contains('entityKind=google_desktop_oauth'),
            contains('errorCode=async_read_failed'),
            contains('errorType='),
          ),
        ),
      );
      expect(logs.join('\n'), isNot(contains('private-canary')));

      expect(transport.closed, isTrue);
      await _expectRetired(consent);
    },
  );

  test(
    'partial scopes never publish identity or pretend full authorization',
    () async {
      var identities = 0;
      final oauth = GoogleDesktopOAuth(
        clientId: _desktopClientId,
        httpClientFactory: () => _TrackingClient((request) async {
          if (request.url.path != '/token') identities++;
          return _token(scopes: 'openid email');
        }),
        openBrowser: (uri) async {
          await _callback(uri);
          return true;
        },
      );
      await expectLater(
        oauth.authorize([_scope]),
        throwsA(
          isA<GoogleConnectorConsentException>()
              .having(
                (error) => error.failure,
                'failure',
                GoogleConnectorConsentFailure.partialGrant,
              )
              .having((error) => error.missingScopes, 'missingScopes', [
                _scope,
              ]),
        ),
      );
      expect(identities, 0);
    },
  );

  test(
    'token response bound rejects oversized original bytes and retires transport',
    () async {
      final transport = _TrackingClient(
        (_) async => http.Response('x' * (64 * 1024 + 1), 200),
      );
      final oauth = GoogleDesktopOAuth(
        clientId: _desktopClientId,
        httpClientFactory: () => transport,
        openBrowser: (uri) async {
          await _callback(uri);
          return true;
        },
      );
      await expectLater(
        oauth.authorize([_scope]),
        throwsA(_type(GoogleConnectorAuthErrorType.providerError)),
      );
      expect(transport.closed, isTrue);
    },
  );

  test(
    'timeout closes token request and joins its real cancellation',
    () async {
      late Uri consent;
      final transport = _HeldTokenClient();
      final oauth = GoogleDesktopOAuth(
        clientId: _desktopClientId,
        deadline: const Duration(milliseconds: 500),
        httpClientFactory: () => transport,
        openBrowser: (uri) async {
          consent = uri;
          await _callback(uri);
          return true;
        },
      );
      await expectLater(
        oauth.authorize([_scope]),
        throwsA(_type(GoogleConnectorAuthErrorType.transientNetwork)),
      );
      expect(transport.closed, isTrue);
      expect(transport.requestSettled, isTrue);
      await _expectRetired(consent);
    },
  );

  test(
    'owner cancellation while token request is held joins close before return',
    () async {
      late Uri consent;
      final cancellation = Completer<void>();
      final transport = _HeldTokenClient();
      final oauth = GoogleDesktopOAuth(
        clientId: _desktopClientId,
        httpClientFactory: () => transport,
        openBrowser: (uri) async {
          consent = uri;
          await _callback(uri);
          return true;
        },
      );
      final grant = oauth.authorize([
        _scope,
      ], cancellation: cancellation.future);
      final observed = expectLater(
        grant,
        throwsA(_type(GoogleConnectorAuthErrorType.userCancelled)),
      );
      await transport.started.future;
      cancellation.complete();
      await observed;
      expect(transport.requestSettled, isTrue);
      await _expectRetired(consent);
    },
  );

  test(
    'passive refresh never opens a browser and has no client secret',
    () async {
      var browserCalls = 0;
      final transport = _TrackingClient((request) async {
        expect(request.bodyFields['grant_type'], 'refresh_token');
        expect(request.bodyFields['refresh_token'], 'synthetic-refresh');
        expect(request.bodyFields.containsKey('client_secret'), isFalse);
        return _token();
      });
      final oauth = GoogleDesktopOAuth(
        clientId: _desktopClientId,
        httpClientFactory: () => transport,
        openBrowser: (_) async {
          browserCalls++;
          return true;
        },
      );
      final old = AccessCredentials(
        AccessToken(
          'Bearer',
          'old-access',
          DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
        ),
        'synthetic-refresh',
        [_scope],
      );
      expect((await oauth.refresh(old)).accessToken.data, 'synthetic-access');
      expect(browserCalls, 0);
      expect(transport.closed, isTrue);
    },
  );

  test(
    'missing desktop configuration refuses before browser or HTTP creation',
    () async {
      var calls = 0;
      final oauth = GoogleDesktopOAuth(
        clientId: '',
        httpClientFactory: () {
          calls++;
          throw StateError('unused');
        },
        openBrowser: (_) async {
          calls++;
          return true;
        },
      );
      await expectLater(
        oauth.authorize([_scope]),
        throwsA(_type(GoogleConnectorAuthErrorType.authUnavailable)),
      );
      expect(calls, 0);
    },
  );

  for (final entry in {
    'invalid_client': GoogleConnectorAuthErrorType.authUnavailable,
    'invalid_grant': GoogleConnectorAuthErrorType.notConnected,
    'provider_canary_raw_description':
        GoogleConnectorAuthErrorType.providerError,
  }.entries) {
    test(
      'token failure ${entry.key} exposes only sanitized category',
      () async {
        final oauth = GoogleDesktopOAuth(
          clientId: _desktopClientId,
          httpClientFactory: () => _TrackingClient(
            (_) async => http.Response(
              jsonEncode({
                'error': entry.key,
                'error_description': 'secret-token-and-user-canary',
              }),
              400,
            ),
          ),
          openBrowser: (uri) async {
            await _callback(uri);
            return true;
          },
        );
        try {
          await oauth.authorize([_scope]);
          fail('must fail');
        } on GoogleConnectorAuthException catch (error) {
          expect(error.type, entry.value);
          expect(error.toString(), isNot(contains('canary')));
          expect(error.fields.keys, ['authErrorType']);
          expect(error, isNot(isA<GoogleDesktopGrantRefusedException>()));
        }
      },
    );
  }

  for (final status in [400, 401]) {
    test('refresh invalid_grant with HTTP $status', () async {
      final oauth = GoogleDesktopOAuth(
        clientId: _desktopClientId,
        httpClientFactory: () => _TrackingClient(
          (_) async => http.Response(
            jsonEncode({
              'error': 'invalid_grant',
              'error_description': 'secret-token-and-user-canary',
            }),
            status,
          ),
        ),
        openBrowser: (_) async => fail('refresh may not open a browser'),
      );
      final old = AccessCredentials(
        AccessToken(
          'Bearer',
          'old-access',
          DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
        ),
        'synthetic-refresh-canary',
        [_scope],
      );
      try {
        await oauth.refresh(old);
        fail('must fail');
      } on GoogleConnectorAuthException catch (error) {
        expect(error.type, GoogleConnectorAuthErrorType.notConnected);
        expect(error.fields.keys, ['authErrorType']);
        expect(error.toString(), isNot(contains('canary')));
        expect(
          error,
          status == 400
              ? isA<GoogleDesktopGrantRefusedException>()
              : isNot(isA<GoogleDesktopGrantRefusedException>()),
        );
      }
    });
  }
}

Matcher _type(GoogleConnectorAuthErrorType type) =>
    isA<GoogleConnectorAuthException>().having(
      (error) => error.type,
      'category',
      type,
    );

http.Response _token({String scopes = '$_scope openid email profile'}) =>
    http.Response(
      jsonEncode({
        'access_token': 'synthetic-access',
        'token_type': 'Bearer',
        'expires_in': 3600,
        'refresh_token': 'synthetic-refresh',
        'scope': scopes,
      }),
      200,
    );
http.Response _identity() => http.Response(
  jsonEncode({
    'sub': 'google-synthetic-sub',
    'email': 'synthetic@example.invalid',
    'email_verified': true,
    'name': 'Synthetic',
  }),
  200,
);

Future<void> _callback(Uri consent, {String? error}) async {
  final redirect = Uri.parse(consent.queryParameters['redirect_uri']!);
  final client = http.Client();
  try {
    final response = await client.get(
      redirect.replace(
        queryParameters: {
          'state': consent.queryParameters['state']!,
          if (error == null) 'code': 'original-code' else 'error': error,
          if (error != null) 'error_description': 'private-canary',
        },
      ),
    );
    expect(response.statusCode, 200);
  } finally {
    client.close();
  }
}

Future<void> _expectRetired(Uri consent) async {
  final callback = Uri.parse(consent.queryParameters['redirect_uri']!);
  final client = http.Client();
  try {
    await expectLater(
      client.get(callback),
      throwsA(isA<http.ClientException>()),
    );
  } finally {
    client.close();
  }
}

class _TrackingClient extends MockClient {
  _TrackingClient(super.handler);
  bool closed = false;
  @override
  void close() {
    closed = true;
    super.close();
  }
}

class _HeldTokenClient extends http.BaseClient {
  final started = Completer<void>();
  final _response = Completer<http.StreamedResponse>();
  bool closed = false;
  bool requestSettled = false;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    started.complete();
    try {
      return await _response.future;
    } finally {
      requestSettled = true;
    }
  }

  @override
  void close() {
    closed = true;
    if (!_response.isCompleted) {
      _response.completeError(http.ClientException('synthetic aborted'));
    }
  }
}
