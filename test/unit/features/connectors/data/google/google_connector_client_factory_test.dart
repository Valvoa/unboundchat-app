// SPDX-License-Identifier: MIT
import '../../../../../helpers/deployment_fixtures.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:googleapis/people/v1.dart' as google_people;
import 'package:http/http.dart' as http;
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  group('GoogleConnectorClientFactory', () {
    late _FakeGoogleSignInAdapter signInAdapter;
    late _QueueHttpClient httpClient;
    late GoogleConnectorClientFactory factory;

    setUp(() {
      signInAdapter = _FakeGoogleSignInAdapter();
      httpClient = _QueueHttpClient();
      factory = GoogleConnectorClientFactory(
        signInAdapter: signInAdapter,
        httpClientFactory: () => httpClient,
      );
    });

    test('passive auth obtains headers without prompting', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer silent-token'});

      final session = await factory.authorize(
        operations: const [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
      );
      addTearDown(session.close);

      expect(signInAdapter.initializeCalls, 1);
      expect(signInAdapter.initializeClientIds.single, isNull);
      expect(
        signInAdapter.initializeServerClientIds.single,
        DeploymentFixtures.publicGoogleWebClientId,
      );
      expect(signInAdapter.authenticateCalls, 0);
      expect(signInAdapter.authorizationRequests, hasLength(1));
      expect(
        signInAdapter.authorizationRequests.single.promptIfNecessary,
        isFalse,
      );
      expect(session.requiredScopes, const [
        google_drive.DriveApi.driveMetadataReadonlyScope,
      ]);
      expect(session.grantedScopes, session.requiredScopes);
    });

    test('passive auth returns notConnected without prompting', () async {
      await expectLater(
        factory.authorize(
          operations: const [GoogleConnectorOperation.gmailContentRead],
          mode: GoogleConnectorAuthMode.passive,
        ),
        throwsA(
          isA<GoogleConnectorAuthException>().having(
            (error) => error.type,
            'type',
            GoogleConnectorAuthErrorType.notConnected,
          ),
        ),
      );

      expect(signInAdapter.authenticateCalls, 0);
      expect(
        signInAdapter.authorizationRequests.single.promptIfNecessary,
        isFalse,
      );
    });

    test('known missing scopes fail before auth calls', () async {
      await expectLater(
        factory.authorize(
          operations: const [GoogleConnectorOperation.calendarEventsWrite],
          mode: GoogleConnectorAuthMode.passive,
          knownGrantedScopes: const [
            google_calendar.CalendarApi.calendarEventsReadonlyScope,
          ],
        ),
        throwsA(
          isA<GoogleConnectorAuthException>()
              .having(
                (error) => error.type,
                'type',
                GoogleConnectorAuthErrorType.scopeMissing,
              )
              .having((error) => error.missingScopes, 'missingScopes', const [
                google_calendar.CalendarApi.calendarEventsScope,
              ]),
        ),
      );

      expect(signInAdapter.initializeCalls, 0);
      expect(signInAdapter.authorizationRequests, isEmpty);
    });

    test('passive auth refuses a credential for a different account', () async {
      const expectedIdentity = GoogleConnectorSignInIdentity(
        id: 'google-user-a',
        email: 'a@example.test',
      );
      signInAdapter.identity = const GoogleConnectorSignInIdentity(
        id: 'google-user-b',
        email: 'b@example.test',
      );
      signInAdapter.headerQueue.add({
        'Authorization': 'Bearer wrong-account-token',
      });

      await expectLater(
        factory.authorize(
          operations: const [GoogleConnectorOperation.gmailSend],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: expectedIdentity.providerAccountIdHash,
        ),
        throwsA(
          isA<GoogleConnectorAuthException>().having(
            (error) => error.type,
            'type',
            GoogleConnectorAuthErrorType.notConnected,
          ),
        ),
      );

      expect(signInAdapter.authorizationRequests, isEmpty);
      expect(httpClient.requests, isEmpty);
    });

    test(
      'passive auth accepts a credential for the expected account',
      () async {
        const identity = GoogleConnectorSignInIdentity(
          id: 'google-user-a',
          email: 'a@example.test',
        );
        signInAdapter.identity = identity;
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer matching-account-token',
        });

        final session = await factory.authorize(
          operations: const [GoogleConnectorOperation.gmailSend],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: identity.providerAccountIdHash,
        );
        addTearDown(session.close);

        expect(
          session.account!.providerAccountIdHash,
          identity.providerAccountIdHash,
        );
        expect(signInAdapter.authorizationRequests, hasLength(1));
      },
    );

    test(
      'interactive auth passes scope hints and prompts for headers',
      () async {
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer prompted-token',
        });

        final session = await factory.authorize(
          operations: const [GoogleConnectorOperation.gmailSend],
          mode: GoogleConnectorAuthMode.interactive,
        );
        addTearDown(session.close);

        expect(signInAdapter.authenticateCalls, 1);
        expect(signInAdapter.authenticateScopeHints.single, const [
          google_gmail.GmailApi.gmailSendScope,
        ]);
        expect(
          signInAdapter.authorizationRequests.single.promptIfNecessary,
          isTrue,
        );
        expect(session.account!.displayEmail, 'person@example.test');
        expect(session.account!.displayName, 'Example Person');
        expect(
          session.account!.providerAccountIdHash,
          isNot(contains('google')),
        );
        expect(
          session.account!.providerAccountIdHash,
          isNot(contains('person')),
        );
      },
    );

    test('interactive cancellation maps to userCancelled', () async {
      signInAdapter.authenticateException = const GoogleAuthException(
        code: GoogleAuthErrorCode.canceled,
      );

      await expectLater(
        factory.authorize(
          operations: const [GoogleConnectorOperation.driveContentRead],
          mode: GoogleConnectorAuthMode.interactive,
        ),
        throwsA(
          isA<GoogleConnectorAuthException>().having(
            (error) => error.type,
            'type',
            GoogleConnectorAuthErrorType.userCancelled,
          ),
        ),
      );
    });

    test('unsupported interactive auth maps to authUnavailable', () async {
      signInAdapter.supportsInteractiveAuth = false;

      await expectLater(
        factory.authorize(
          operations: const [GoogleConnectorOperation.driveContentRead],
          mode: GoogleConnectorAuthMode.interactive,
        ),
        throwsA(
          isA<GoogleConnectorAuthException>().having(
            (error) => error.type,
            'type',
            GoogleConnectorAuthErrorType.authUnavailable,
          ),
        ),
      );

      expect(signInAdapter.authenticateCalls, 0);
      expect(signInAdapter.authorizationRequests, isEmpty);
    });

    test('unsupported token invalidation returns 401 without replay', () async {
      signInAdapter.identity = const GoogleConnectorSignInIdentity(
        id: 'google-user-1',
        email: 'person@example.test',
      );
      httpClient.responses.add(_streamedResponse(401));
      final client = GoogleConnectorRefreshingAuthClient(
        authAdapter: _LegacyAdapter(signInAdapter),
        scopes: const [],
        headers: const {'Authorization': 'Bearer first-token'},
        inner: httpClient,
      );
      addTearDown(client.close);
      final response = await client.send(
        http.Request('GET', Uri.https('googleapis.example.test', '/drive')),
      );
      expect(response.statusCode, 401);
      expect(response, isA<GoogleConnectorUnreplayedResponse>());
      expect(
        (response as GoogleConnectorUnreplayedResponse).skipReason,
        GoogleConnectorReplaySkipReason.tokenInvalidationUnavailable,
      );
      expect(httpClient.requests, hasLength(1));
      expect(signInAdapter.clearedTokens, isEmpty);
      expect(signInAdapter.authorizationRequests, isEmpty);
    });

    test(
      '401 refresh retries replayable requests once with new headers',
      () async {
        const identity = GoogleConnectorSignInIdentity(
          id: 'google-user-1',
          email: 'person@example.test',
        );
        signInAdapter.identity = identity;
        signInAdapter.headerQueue
          ..add({'Authorization': 'Bearer first-token'})
          ..add({'Authorization': 'Bearer refreshed-token'});
        httpClient.responses
          ..add(_streamedResponse(401))
          ..add(_streamedResponse(200, body: 'ok'));

        final session = await factory.authorize(
          operations: const [GoogleConnectorOperation.driveContentRead],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: identity.providerAccountIdHash,
        );
        addTearDown(session.close);

        httpClient.beforeSend = (_) {
          if (httpClient.requests.length == 1) {
            expect(
              signInAdapter.clearedTokens,
              ['first-token'],
              reason: 'Actual token invalidation precedes physical replay',
            );
          }
        };
        final request = http.Request(
          'GET',
          Uri.parse('https://googleapis.example.test/drive'),
        );
        final response = await session.client.send(request);

        expect(response.statusCode, 200);
        expect(signInAdapter.authorizationRequests, hasLength(2));
        expect(
          signInAdapter.authorizationRequests.map(
            (request) => request.promptIfNecessary,
          ),
          [false, false],
        );
        expect(httpClient.requests, hasLength(2));
        expect(
          httpClient.requests.first.headers['Authorization'],
          'Bearer first-token',
        );
        expect(
          httpClient.requests.last.headers['Authorization'],
          'Bearer refreshed-token',
        );
      },
    );

    test('401 replays bounded streamed bytes with one refresh', () async {
      signInAdapter.headerQueue
        ..add({'Authorization': 'Bearer first-token'})
        ..add({'Authorization': 'Bearer refreshed-token'});
      httpClient.responses
        ..add(_streamedResponse(401))
        ..add(_streamedResponse(200, body: 'ok'));
      final session = await factory.authorize(
        operations: const [GoogleConnectorOperation.driveFileWrite],
        mode: GoogleConnectorAuthMode.passive,
      );
      addTearDown(session.close);

      final request = http.StreamedRequest(
        'POST',
        Uri.parse('https://googleapis.example.test/upload'),
      )..contentLength = 4;
      request.sink.add([1, 2, 3, 4]);
      unawaited(request.sink.close());
      final response = await session.client.send(request);

      expect(response.statusCode, 200);
      expect(signInAdapter.authorizationRequests, hasLength(2));
      expect(httpClient.requests, hasLength(2));
      expect(httpClient.bodies, [
        [1, 2, 3, 4],
        [1, 2, 3, 4],
      ]);
      expect(
        httpClient.requests.first.headers['Authorization'],
        'Bearer first-token',
      );
      expect(
        httpClient.requests.last.headers['Authorization'],
        'Bearer refreshed-token',
      );
    });

    test('401 replays a bounded Google-style request', () async {
      signInAdapter.headerQueue
        ..add({'Authorization': 'Bearer first-token'})
        ..add({'Authorization': 'Bearer refreshed-token'});
      httpClient.responses
        ..add(_streamedResponse(401))
        ..add(_streamedResponse(200));
      final session = await factory.authorize(
        operations: const [GoogleConnectorOperation.driveFileWrite],
        mode: GoogleConnectorAuthMode.passive,
      );
      addTearDown(session.close);

      final request = _HeaderLengthRequest(
        Uri.parse('https://googleapis.example.test/upload'),
        Stream.value([5, 6, 7]),
      );
      final response = await session.client.send(request);

      expect(response.statusCode, 200);
      expect(signInAdapter.authorizationRequests, hasLength(2));
      expect(httpClient.bodies, [
        [5, 6, 7],
        [5, 6, 7],
      ]);
    });

    test('401 keeps an unknown stream and gives a typed reason', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer first-token'});
      httpClient.responses.add(_streamedResponse(401, body: 'unauthorized'));
      final session = await factory.authorize(
        operations: const [GoogleConnectorOperation.driveFileWrite],
        mode: GoogleConnectorAuthMode.passive,
      );
      addTearDown(session.close);

      final request = http.StreamedRequest(
        'POST',
        Uri.parse('https://googleapis.example.test/upload'),
      );
      request.sink.add([1, 2, 3]);
      unawaited(request.sink.close());
      final response = await session.client.send(request);

      expect(response.statusCode, 401);
      expect(response, isA<GoogleConnectorUnreplayedResponse>());
      expect(
        (response as GoogleConnectorUnreplayedResponse).skipReason,
        GoogleConnectorReplaySkipReason.unknownBodyLength,
      );
      expect(await response.stream.bytesToString(), 'unauthorized');
      expect(signInAdapter.authorizationRequests, hasLength(1));
      expect(httpClient.requests, hasLength(1));
      expect(httpClient.bodies.single, [1, 2, 3]);
    });

    test('a second 401 does not start another refresh', () async {
      signInAdapter.headerQueue
        ..add({'Authorization': 'Bearer first-token'})
        ..add({'Authorization': 'Bearer refreshed-token'});
      httpClient.responses
        ..add(_streamedResponse(401))
        ..add(_streamedResponse(401));
      final session = await factory.authorize(
        operations: const [GoogleConnectorOperation.driveFileWrite],
        mode: GoogleConnectorAuthMode.passive,
      );
      addTearDown(session.close);

      final request = http.StreamedRequest(
        'POST',
        Uri.parse('https://googleapis.example.test/upload'),
      )..contentLength = 1;
      request.sink.add([7]);
      unawaited(request.sink.close());
      final response = await session.client.send(request);

      expect(response.statusCode, 401);
      expect(signInAdapter.authorizationRequests, hasLength(2));
      expect(httpClient.requests, hasLength(2));
    });

    test(
      '401 refresh refuses headers after the active identity changes',
      () async {
        const expectedIdentity = GoogleConnectorSignInIdentity(
          id: 'google-user-a',
          email: 'a@example.test',
        );
        signInAdapter.identity = expectedIdentity;
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer account-a-token',
        });
        httpClient.responses.add(_streamedResponse(401));
        final session = await factory.authorize(
          operations: const [GoogleConnectorOperation.driveContentRead],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: expectedIdentity.providerAccountIdHash,
        );
        addTearDown(session.close);
        httpClient.afterDispatch = () {
          expect(httpClient.requests, hasLength(1));
          signInAdapter.identity = const GoogleConnectorSignInIdentity(
            id: 'google-user-b',
            email: 'b@example.test',
          );
        };

        await expectLater(
          session.client.send(
            http.Request(
              'GET',
              Uri.parse('https://googleapis.example.test/drive'),
            ),
          ),
          throwsA(
            isA<GoogleConnectorAuthException>().having(
              (error) => error.type,
              'type',
              GoogleConnectorAuthErrorType.notConnected,
            ),
          ),
        );

        expect(httpClient.requests, hasLength(1));
        expect(signInAdapter.authorizationRequests, hasLength(1));
      },
    );

    test(
      'account change before dispatch sends zero physical requests',
      () async {
        const origin = GoogleConnectorSignInIdentity(
          id: 'google-user-a',
          email: 'a@example.test',
        );
        signInAdapter.identity = origin;
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer account-a-token',
        });
        final session = await factory.authorize(
          operations: const [GoogleConnectorOperation.driveContentRead],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: origin.providerAccountIdHash,
        );
        addTearDown(session.close);
        signInAdapter.identity = const GoogleConnectorSignInIdentity(
          id: 'google-user-b',
          email: 'b@example.test',
        );
        await expectLater(
          session.client.send(
            http.Request('GET', Uri.https('googleapis.example.test', '/drive')),
          ),
          throwsA(
            isA<GoogleConnectorAuthException>().having(
              (error) => error.type,
              'type',
              GoogleConnectorAuthErrorType.notConnected,
            ),
          ),
        );
        expect(httpClient.requests, isEmpty);
        expect(signInAdapter.authorizationRequests, hasLength(1));
        expect(signInAdapter.clearedTokens, isEmpty);
      },
    );

    test('typed clients request only their required scopes', () async {
      const identity = GoogleConnectorSignInIdentity(
        id: 'google-user-1',
        email: 'person@example.test',
      );
      signInAdapter.identity = identity;
      signInAdapter.headerQueue.addAll([
        {'Authorization': 'Bearer drive-token'},
        {'Authorization': 'Bearer gmail-token'},
        {'Authorization': 'Bearer calendar-token'},
        {'Authorization': 'Bearer people-token'},
      ]);

      final driveClient = await factory.driveApi(
        operations: const [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: identity.providerAccountIdHash,
      );
      final gmailClient = await factory.gmailApi(
        operations: const [GoogleConnectorOperation.gmailContentRead],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: identity.providerAccountIdHash,
      );
      final calendarClient = await factory.calendarApi(
        operations: const [GoogleConnectorOperation.calendarEventsRead],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: identity.providerAccountIdHash,
      );
      final peopleClient = await factory.peopleApi(
        operations: const [GoogleConnectorOperation.contactsRead],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: identity.providerAccountIdHash,
      );
      addTearDown(driveClient.close);
      addTearDown(gmailClient.close);
      addTearDown(calendarClient.close);
      addTearDown(peopleClient.close);

      expect(driveClient.api, isA<google_drive.DriveApi>());
      expect(gmailClient.api, isA<google_gmail.GmailApi>());
      expect(calendarClient.api, isA<google_calendar.CalendarApi>());
      expect(peopleClient.api, isA<google_people.PeopleServiceApi>());
      expect(signInAdapter.authorizationRequests.map((r) => r.scopes), [
        const [google_drive.DriveApi.driveMetadataReadonlyScope],
        const [google_gmail.GmailApi.gmailReadonlyScope],
        const [google_calendar.CalendarApi.calendarEventsReadonlyScope],
        const [google_people.PeopleServiceApi.contactsReadonlyScope],
      ]);
    });

    test('disconnect initializes and clears the platform session', () async {
      await factory.disconnect();

      expect(signInAdapter.initializeCalls, 1);
      expect(signInAdapter.disconnectCalls, 1);
    });
  });
}

class _FakeGoogleSignInAdapter
    implements
        GoogleConnectorSignInAdapter,
        GoogleConnectorAuthorizationLifecycle {
  @override
  int get authorizationEpoch => _epoch;
  int _epoch = 0;
  final clearedTokens = <String>[];
  @override
  Future<void> restoreAuthorization(
    List<String> scopes,
    String expectedHash,
  ) async {}
  @override
  Future<void> clearAuthorizationToken(String accessToken) async {
    clearedTokens.add(accessToken);
  }

  @override
  void dispose() {
    _epoch++;
  }

  int initializeCalls = 0;
  int authenticateCalls = 0;
  int disconnectCalls = 0;
  bool supportsInteractiveAuth = true;
  Object? authenticateException;

  final headerQueue = <Map<String, String>?>[];
  final initializeClientIds = <String?>[];
  final initializeServerClientIds = <String?>[];
  final authorizationRequests = <_AuthorizationRequest>[];
  final authenticateScopeHints = <List<String>>[];
  GoogleConnectorSignInIdentity? _identity;

  @override
  GoogleConnectorSignInIdentity? get currentIdentity => _identity;

  set identity(GoogleConnectorSignInIdentity? value) {
    if (_identity?.id != value?.id) {
      _epoch++;
    }
    _identity = value;
  }

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {
    initializeCalls++;
    initializeClientIds.add(clientId);
    initializeServerClientIds.add(serverClientId);
  }

  @override
  bool supportsAuthenticate() => supportsInteractiveAuth;

  @override
  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  }) async {
    authenticateCalls++;
    authenticateScopeHints.add(List.unmodifiable(scopeHint));
    final exception = authenticateException;
    if (exception != null) {
      throw exception;
    }
    _identity = const GoogleConnectorSignInIdentity(
      id: 'google-user-1',
      email: 'person@example.test',
      displayName: 'Example Person',
    );
    return _identity!;
  }

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
    String? expectedProviderAccountIdHash,
  }) async {
    authorizationRequests.add(
      _AuthorizationRequest(
        scopes: List.unmodifiable(scopes),
        promptIfNecessary: promptIfNecessary,
      ),
    );
    if (headerQueue.isEmpty) return null;
    return headerQueue.removeAt(0);
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    _epoch++;
    _identity = null;
  }
}

class _AuthorizationRequest {
  const _AuthorizationRequest({
    required this.scopes,
    required this.promptIfNecessary,
  });

  final List<String> scopes;
  final bool promptIfNecessary;
}

class _QueueHttpClient extends http.BaseClient {
  final responses = <http.StreamedResponse>[];
  final requests = <http.BaseRequest>[];
  final bodies = <List<int>>[];
  var closed = false;
  void Function(http.BaseRequest)? beforeSend;
  void Function()? afterDispatch;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    beforeSend?.call(request);
    requests.add(request);
    bodies.add(await request.finalize().toBytes());
    afterDispatch?.call();
    if (responses.isEmpty) {
      return _streamedResponse(200);
    }
    return responses.removeAt(0);
  }

  @override
  void close() {
    closed = true;
    super.close();
  }
}

class _HeaderLengthRequest extends http.BaseRequest {
  _HeaderLengthRequest(Uri url, this.body) : super('POST', url) {
    headers['content-length'] = '3';
  }

  final Stream<List<int>> body;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(body);
  }
}

http.StreamedResponse _streamedResponse(int statusCode, {String body = ''}) {
  return http.StreamedResponse(Stream.value(utf8.encode(body)), statusCode);
}

class _LegacyAdapter implements GoogleConnectorSignInAdapter {
  _LegacyAdapter(this.delegate);
  final GoogleConnectorSignInAdapter delegate;
  @override
  GoogleConnectorSignInIdentity? get currentIdentity =>
      delegate.currentIdentity;
  @override
  Future<void> initialize({String? clientId, String? serverClientId}) =>
      delegate.initialize(clientId: clientId, serverClientId: serverClientId);
  @override
  bool supportsAuthenticate() => delegate.supportsAuthenticate();
  @override
  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  }) => delegate.authenticate(scopeHint: scopeHint);
  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
    String? expectedProviderAccountIdHash,
  }) => delegate.authorizationHeaders(
    scopes,
    promptIfNecessary: promptIfNecessary,
    expectedProviderAccountIdHash: expectedProviderAccountIdHash,
  );
  @override
  Future<void> disconnect() => delegate.disconnect();
}
