// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:unbound_platform/unbound_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:http/http.dart' as http;
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_draft.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_account_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_write_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/services/sync/google_sign_in_initialization.dart';

import '../../../../../helpers/fake_connector_secure_account_store.dart';
import '../../../../../helpers/test_database.dart';

class _Sdk extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  final events = StreamController<AuthenticationEvent>.broadcast();
  final cleared = <String>[];
  bool sdkCreatesEvents = false;
  String lightweightToken = 'synthetic-id-token';
  Future<AuthenticationResults?>? lightweightReply;
  final lightweightEntered = Completer<void>();
  var lightweightCalls = 0;
  var authenticateCalls = 0;
  Object? authenticateError;
  AuthenticationResults? authenticateReply;
  bool denyInteractiveScopes = false;
  List<String>? authenticateScopes;
  final authorizationRequests = <AuthorizationRequestDetails>[];
  @override
  bool supportsAuthenticate() => true;
  @override
  bool authorizationRequiresUserInteraction() => true;
  @override
  Future<AuthenticationResults> authenticate(
    AuthenticateParameters params,
  ) async {
    authenticateCalls++;
    authenticateScopes = params.scopeHint;
    final reply = authenticateReply;
    if (reply != null) return reply;
    throw authenticateError ??
        StateError('Passive connector must not authenticate interactively');
  }

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    authorizationRequests.add(params.request);
    if (denyInteractiveScopes &&
        !params.request.promptIfUnauthorized &&
        params.request.scopes.contains(
          GoogleConnectorOperation.calendarListRead.requiredScopes.single,
        )) {
      return null;
    }
    return const ClientAuthorizationTokenData(
      accessToken: 'apple-cached-token',
    );
  }

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) async => null;
  @override
  Future<void> signOut(SignOutParams params) async {
    events.add(AuthenticationEventSignOut());
  }

  @override
  Future<void> disconnect(DisconnectParams params) async {
    events.add(AuthenticationEventSignOut());
  }

  @override
  Stream<AuthenticationEvent>? get authenticationEvents =>
      sdkCreatesEvents ? null : events.stream;
  @override
  Future<void> init(InitParameters params) async {}
  @override
  Future<AuthenticationResults?> attemptLightweightAuthentication(
    AttemptLightweightAuthenticationParameters params,
  ) async {
    lightweightCalls++;
    if (!lightweightEntered.isCompleted) lightweightEntered.complete();
    if (lightweightReply != null) return lightweightReply!;
    if (defaultTargetPlatform == TargetPlatform.android) {
      throw StateError(
        'Android passive flow must not enter Credential Manager',
      );
    }
    return AuthenticationResults(
      user: const GoogleSignInUserData(
        id: 'account-a',
        email: 'a@example.test',
      ),
      authenticationTokens: AuthenticationTokenData(idToken: lightweightToken),
    );
  }

  @override
  Future<void> clearAuthorizationToken(
    ClearAuthorizationTokenParams params,
  ) async {
    cleared.add(params.accessToken);
  }
}

class _Http extends http.BaseClient {
  final headers = <Map<String, String>>[];
  final responses = <Completer<http.StreamedResponse>>[];
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    headers.add(Map.of(request.headers));
    await request.finalize().drain<void>();
    if (responses.isNotEmpty) return responses.removeAt(0).future;
    return http.StreamedResponse(const Stream.empty(), 200);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(
    'com.marko.unboundchat/google_connector_authorization',
  );
  const identity = GoogleConnectorSignInIdentity(
    id: 'account-a',
    email: 'a@example.test',
  );
  const operation = GoogleConnectorOperation.driveContentRead;
  late _Sdk sdk;
  late GoogleSignInPlatform previous;
  late GoogleConnectorClientFactory factory;
  late _Http network;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall) answer;
  late GoogleSignInConnectorAdapter adapter;

  Map<String, Object?> granted(
    MethodCall call, {
    String token = 'cached-token',
  }) => {
    'hasResolution': false,
    'id': identity.id,
    'email': identity.email,
    'grantedScopes': (call.arguments as Map)['scopes'],
    'accessToken': token,
  };

  setUp(() {
    previous = GoogleSignInPlatform.instance;
    sdk = _Sdk();
    GoogleSignInPlatform.instance = sdk;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls = [];
    answer = (call) async => granted(call);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) {
          calls.add(call);
          return answer(call);
        });
    adapter = GoogleSignInConnectorAdapter(
      googleSignInInitialization: GoogleSignInInitialization.forTesting(
        initialize: ({clientId, serverClientId}) =>
            GoogleSignIn.instance.initialize(serverClientId: serverClientId),
      ),
    );
    network = _Http();
    factory = GoogleConnectorClientFactory(
      signInAdapter: adapter,
      httpClientFactory: () => network,
    );
  });
  tearDown(() async {
    factory.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await sdk.events.close();
    GoogleSignInPlatform.instance = previous;
    debugDefaultTargetPlatformOverride = null;
  });

  Future<GoogleConnectorAuthorizedSession> authorize() => factory.authorize(
    operations: const [operation],
    mode: GoogleConnectorAuthMode.passive,
    expectedProviderAccountIdHash: identity.providerAccountIdHash,
  );

  for (final code in GoogleSignInExceptionCode.values) {
    test('Play maps SDK error $code to a vendor-free category', () async {
      await adapter.initialize();
      sdk.authenticateError = GoogleSignInException(code: code);
      await expectLater(
        platformGoogleAuth.native.authenticate(),
        throwsA(
          isA<GoogleAuthException>().having(
            (e) => e.code.name,
            'code',
            code.name,
          ),
        ),
      );
    });
  }

  test(
    'actual Android adapter restores through no-resolution channel without Credential Manager',
    () async {
      final session = await authorize();
      expect(
        session.account?.providerAccountIdHash,
        identity.providerAccountIdHash,
      );
      expect(calls.single.method, 'authorizeWithoutResolution');
      expect(sdk.lightweightCalls, 0);
      await session.client.send(
        http.Request('GET', Uri.parse('https://googleapis.example.test/drive')),
      );
      expect(network.headers.single['Authorization'], 'Bearer cached-token');
    },
  );

  test(
    'Apple native adapter uses genuine previous-sign-in restoration and passive scopes',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final session = await authorize();
      expect(
        session.account?.providerAccountIdHash,
        identity.providerAccountIdHash,
      );
      expect(sdk.lightweightCalls, 1);
      expect(sdk.authenticateCalls, 0);
      expect(calls, isEmpty);
      expect(sdk.authorizationRequests.single.promptIfUnauthorized, isFalse);
    },
  );

  for (final failure in [
    'resolution',
    'missing_id',
    'missing_scope',
    'foreign_account',
  ]) {
    test(
      'actual Android adapter refuses $failure before HTTP admission',
      () async {
        answer = (call) async {
          final reply = granted(call);
          switch (failure) {
            case 'resolution':
              reply['hasResolution'] = true;
            case 'missing_id':
              reply['id'] = null;
            case 'missing_scope':
              reply['grantedScopes'] = <String>[];
            case 'foreign_account':
              reply['id'] = 'account-b';
          }
          return reply;
        };
        await expectLater(
          authorize(),
          throwsA(isA<GoogleConnectorAuthException>()),
        );
        expect(network.headers, isEmpty);
        expect(sdk.lightweightCalls, 0);
      },
    );
  }

  test('actual SDK A to B to A events revoke a held passive reply', () async {
    final gate = Completer<Object?>();
    answer = (_) => gate.future;
    final pending = authorize();
    final rejected = expectLater(
      pending,
      throwsA(isA<GoogleConnectorAuthException>()),
    );
    while (calls.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    for (final id in ['account-b', 'account-a']) {
      sdk.events.add(
        AuthenticationEventSignIn(
          user: GoogleSignInUserData(id: id, email: '$id@example.test'),
          authenticationTokens: const AuthenticationTokenData(
            idToken: 'synthetic-id-token',
          ),
        ),
      );
    }
    await Future<void>.delayed(Duration.zero);
    gate.complete(granted(calls.single));
    await rejected;
    expect(network.headers, isEmpty);
  });

  test(
    'actual Android cached token is invalidated before reauthorization; late old401 cannot clear fresh token',
    () async {
      answer = (call) async {
        if (calls.length > 1) expect(sdk.cleared, ['cached-token']);
        return granted(
          call,
          token: calls.length == 1 ? 'cached-token' : 'fresh-token',
        );
      };
      final session = await authorize();
      final first = Completer<http.StreamedResponse>();
      final second = Completer<http.StreamedResponse>();
      network.responses.addAll([first, second]);
      final send1 = session.client.send(
        http.Request('GET', Uri.parse('https://googleapis.example.test/one')),
      );
      final send2 = session.client.send(
        http.Request('GET', Uri.parse('https://googleapis.example.test/two')),
      );
      while (network.headers.length < 2) {
        await Future<void>.delayed(Duration.zero);
      }
      first.complete(http.StreamedResponse(const Stream.empty(), 401));
      expect((await send1).statusCode, 200);
      second.complete(http.StreamedResponse(const Stream.empty(), 401));
      expect((await send2).statusCode, 200);
      expect(sdk.cleared, ['cached-token']);
      expect(calls, hasLength(2));
      expect(network.headers.map((h) => h['Authorization']), [
        'Bearer cached-token',
        'Bearer cached-token',
        'Bearer fresh-token',
        'Bearer fresh-token',
      ]);
    },
  );
  test(
    'public SDK event before native restore return accepts only exact candidate token proof',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final reply = Completer<AuthenticationResults?>();
      sdk.lightweightReply = reply.future;
      final seen = Completer<void>();
      final observation = GoogleSignIn.instance.authenticationEvents.listen((
        event,
      ) {
        if (event is GoogleSignInAuthenticationEventSignIn &&
            !seen.isCompleted) {
          seen.complete();
        }
      });
      addTearDown(observation.cancel);
      final pending = authorize();
      await sdk.lightweightEntered.future;
      sdk.events.add(
        const AuthenticationEventSignIn(
          user: GoogleSignInUserData(id: 'account-a', email: 'a@example.test'),
          authenticationTokens: AuthenticationTokenData(
            idToken: 'synthetic-id-token',
          ),
        ),
      );
      await seen.future;
      reply.complete(
        const AuthenticationResults(
          user: GoogleSignInUserData(id: 'account-a', email: 'a@example.test'),
          authenticationTokens: AuthenticationTokenData(
            idToken: 'synthetic-id-token',
          ),
        ),
      );
      final session = await pending;
      expect(
        (await session.client.send(
          http.Request(
            'GET',
            Uri.parse('https://googleapis.example.test/owned'),
          ),
        )).statusCode,
        200,
      );
      expect(sdk.authenticateCalls, 0);
    },
  );

  test(
    'same-ID foreign public SDK token event revokes held Android restoration',
    () async {
      final entered = Completer<void>(),
          reply = Completer<Object?>(),
          seen = Completer<void>();
      answer = (_) {
        entered.complete();
        return reply.future;
      };
      final observation = GoogleSignIn.instance.authenticationEvents.listen((
        event,
      ) {
        if (event is GoogleSignInAuthenticationEventSignIn &&
            !seen.isCompleted) {
          seen.complete();
        }
      });
      addTearDown(observation.cancel);
      final pending = authorize();
      final refusal = expectLater(
        pending,
        throwsA(isA<GoogleConnectorAuthException>()),
      );
      await entered.future;
      sdk.events.add(
        const AuthenticationEventSignIn(
          user: GoogleSignInUserData(id: 'account-a', email: 'a@example.test'),
          authenticationTokens: AuthenticationTokenData(
            idToken: 'foreign-rotated-token',
          ),
        ),
      );
      await seen.future;
      reply.complete(granted(calls.single));
      await refusal;
      expect(network.headers, isEmpty);
    },
  );

  test(
    'genuine delayed public SDK own event after actual restore return does not revoke owned client',
    () async {
      factory.dispose();
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      sdk.sdkCreatesEvents =
          true; // Public GoogleSignIn creates its own actual event.
      final entered = Completer<void>(),
          release = Completer<void>(),
          delivered = Completer<void>(),
          foreignDelivered = Completer<void>();
      var heldFirst = false;
      final stream = platformGoogleAuth.native.authenticationEvents
          .asyncMap((event) async {
            if (event is GoogleAuthenticationSignIn && !heldFirst) {
              heldFirst = true;
              entered.complete();
              await release.future;
            }
            return event;
          })
          .map((event) {
            if (event is GoogleAuthenticationSignIn) {
              if (!delivered.isCompleted) {
                delivered.complete();
              } else {
                foreignDelivered.complete();
              }
            }
            return event;
          });
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      adapter = GoogleSignInConnectorAdapter(
        authenticationEvents: stream,
        googleSignInInitialization: GoogleSignInInitialization.forTesting(
          initialize: ({clientId, serverClientId}) =>
              GoogleSignIn.instance.initialize(serverClientId: serverClientId),
        ),
      );
      factory = GoogleConnectorClientFactory(
        signInAdapter: adapter,
        httpClientFactory: () => network,
      );
      final session = await authorize();
      await entered.future;
      final epoch = adapter.authorizationEpoch;
      expect(
        (await session.client.send(
          http.Request(
            'GET',
            Uri.parse('https://googleapis.example.test/before'),
          ),
        )).statusCode,
        200,
      );
      release.complete();
      await delivered.future;
      expect(adapter.authorizationEpoch, epoch);
      expect(
        (await session.client.send(
          http.Request(
            'GET',
            Uri.parse('https://googleapis.example.test/after'),
          ),
        )).statusCode,
        200,
      );
      expect(sdk.lightweightCalls, 1);
      expect(sdk.authenticateCalls, 0);
      expect(network.headers, hasLength(2));
      sdk.lightweightToken = 'foreign-same-id-new-token';
      final replacement = await GoogleSignIn.instance
          .attemptLightweightAuthentication();
      expect(replacement?.id, identity.id);
      await foreignDelivered.future;
      await expectLater(
        session.client.send(
          http.Request(
            'GET',
            Uri.parse('https://googleapis.example.test/foreign'),
          ),
        ),
        throwsA(isA<GoogleConnectorAuthException>()),
      );
      expect(
        network.headers,
        hasLength(2),
        reason:
            'same-ID different SDK object/token is not an own-event exemption',
      );
    },
  );

  for (final chosenId in ['account-a', 'account-b']) {
    test(
      'actual native chooser event preserves previous authorization on $chosenId refusal',
      () async {
        factory.dispose();
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        sdk.sdkCreatesEvents = true;
        final eventSeen = Completer<void>();
        var choosing = false;
        final stream = platformGoogleAuth.native.authenticationEvents.map((
          event,
        ) {
          if (choosing &&
              event is GoogleAuthenticationSignIn &&
              !eventSeen.isCompleted) {
            eventSeen.complete();
          }
          return event;
        });
        adapter = GoogleSignInConnectorAdapter(
          authenticationEvents: stream,
          googleSignInInitialization: GoogleSignInInitialization.forTesting(
            initialize: ({clientId, serverClientId}) => GoogleSignIn.instance
                .initialize(serverClientId: serverClientId),
          ),
        );
        factory = GoogleConnectorClientFactory(
          signInAdapter: adapter,
          httpClientFactory: () => network,
        );
        final previous = await authorize();
        final epoch = adapter.authorizationEpoch;
        sdk.authenticateReply = AuthenticationResults(
          user: GoogleSignInUserData(
            id: chosenId,
            email: '$chosenId@example.test',
          ),
          authenticationTokens: const AuthenticationTokenData(
            idToken: 'chooser-token',
          ),
        );
        sdk.denyInteractiveScopes = true;
        choosing = true;
        const requested = [
          GoogleConnectorOperation.calendarEventsRead,
          GoogleConnectorOperation.calendarListRead,
        ];
        await expectLater(
          factory.authorize(
            operations: requested,
            mode: GoogleConnectorAuthMode.interactive,
            expectedProviderAccountIdHash: identity.providerAccountIdHash,
            bindingConsent: true,
          ),
          throwsA(
            isA<GoogleConnectorConsentException>().having(
              (error) => error.failure,
              'failure',
              chosenId == 'account-a'
                  ? GoogleConnectorConsentFailure.partialGrant
                  : GoogleConnectorConsentFailure.accountMismatch,
            ),
          ),
        );
        await eventSeen.future;
        expect(
          sdk.authenticateScopes,
          requiredGoogleConnectorScopesForOperations(requested),
        );
        expect(adapter.authorizationEpoch, epoch);
        expect(
          adapter.currentIdentity?.providerAccountIdHash,
          identity.providerAccountIdHash,
        );
        expect(
          (await previous.client.get(
            Uri.https('googleapis.example.test', '/old'),
          )).statusCode,
          200,
        );
        final passive = await authorize();
        expect(
          (await passive.client.get(
            Uri.https('googleapis.example.test', '/new'),
          )).statusCode,
          200,
        );
        expect(sdk.authorizationRequests.last.userId, identity.id);
        expect(sdk.authorizationRequests.last.promptIfUnauthorized, isFalse);
        expect(
          sdk.authorizationRequests.map((request) => request.userId),
          everyElement(identity.id),
        );
        expect(network.headers, hasLength(2));
        expect(sdk.authenticateCalls, 1);
        previous.close();
        passive.close();
      },
    );
  }

  for (final operation in [
    'create',
    'create-refresh',
    'list',
    'availability',
  ]) {
    test('Android Calendar $operation clears only the contradicted grant for '
        'the exact Google account until a successful reconnect', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final metadata = ConnectorMetadataRepository(db);
      final container = ProviderContainer(
        overrides: [
          connectorMetadataRepositoryProvider.overrideWithValue(metadata),
          googleConnectorClientFactoryProvider.overrideWithValue(factory),
        ],
      );
      addTearDown(container.dispose);
      final fixedTime = DateTime.utc(2026, 6, 25);
      final list =
          GoogleConnectorOperation.calendarListRead.requiredScopes.single;
      final read =
          GoogleConnectorOperation.calendarEventsRead.requiredScopes.single;
      final write =
          GoogleConnectorOperation.calendarEventsWrite.requiredScopes.single;
      final refresh = operation == 'create-refresh';
      final missing = switch (operation) {
        'availability' => read,
        'create-refresh' => write,
        _ => list,
      };
      final scopes = [read, list, write];
      final own = await metadata.upsertAccount(
        provider: ConnectorProviderType.googleCalendar.storageValue,
        providerAccountIdHash: identity.providerAccountIdHash,
        grantedScopes: scopes,
        lastAuthAt: fixedTime,
      );
      final sibling = await metadata.upsertAccount(
        provider: ConnectorProviderType.gmail.storageValue,
        providerAccountIdHash: identity.providerAccountIdHash,
        grantedScopes: scopes,
        lastAuthAt: fixedTime,
        status: ConnectorAccountStatuses.authRequired,
      );
      final other = await metadata.upsertAccount(
        provider: own.provider,
        providerAccountIdHash: const GoogleConnectorSignInIdentity(
          id: 'account-b',
          email: 'b@example.test',
        ).providerAccountIdHash,
        grantedScopes: scopes,
        lastAuthAt: fixedTime.add(const Duration(days: 1)),
      );
      if (refresh) {
        network.responses.add(
          Completer<http.StreamedResponse>()
            ..complete(http.StreamedResponse(const Stream.empty(), 401)),
        );
      }
      answer = (call) async {
        if (refresh && network.headers.isEmpty) return granted(call);
        return granted(call)
          ..['grantedScopes'] = scopes
              .where((scope) => scope != missing)
              .toList();
      };
      if (operation == 'create' || refresh) {
        final client = GoogleCalendarWriteClient(
          clientFactory: factory,
          metadataRepository: metadata,
        );
        final result = await client.createEvent(
          CalendarEventCreateRequest(
            accountId: own.id,
            draft: const AgentCalendarEventDraft(
              title: 'Synthetic event',
              startTime: '2026-06-25T09:00:00+02:00',
              endTime: '2026-06-25T09:30:00+02:00',
              timeZone: 'Europe/Zagreb',
              status: AgentCalendarEventDraftStatus.ready,
            ),
          ),
        );
        expect(result.errorType, CalendarWriteErrorType.scopeMissing);
        expect(result.affectedAccountRef, own.accountUuid);
        expect(
          result.missingOperation,
          refresh
              ? GoogleConnectorOperation.calendarEventsWrite
              : GoogleConnectorOperation.calendarListRead,
        );
        expect(result.preDispatchRefusal, isNotNull);
      } else {
        final client = container.read(googleCalendarReadClientProvider);
        final account = ConnectorMetadataSyncAccount(
          id: own.id,
          accountUuid: own.accountUuid,
          providerAccountIdHash: own.providerAccountIdHash,
          provider: ConnectorProviderType.googleCalendar,
          grantedScopes: scopes,
        );
        final end = fixedTime.add(const Duration(days: 1));
        final token = ConnectorMetadataSyncCancellationToken(() => false);
        final result = operation == 'list'
            ? client.listEvents(
                GoogleCalendarReadRequest(
                  account: account,
                  startTime: fixedTime,
                  endTime: end,
                  maxResults: 10,
                  cancellationToken: token,
                ),
              )
            : client.listBusy(
                GoogleCalendarBusyRequest(
                  account: account,
                  startTime: fixedTime,
                  endTime: end,
                  maxBusyIntervals: 10,
                  cancellationToken: token,
                ),
              );
        await expectLater(
          result,
          throwsA(
            isA<ConnectorMetadataSyncException>().having(
              (error) => error.type.storageValue,
              'type',
              'scope_missing',
            ),
          ),
        );
      }
      expect(network.headers, hasLength(refresh ? 1 : 0));
      expect(sdk.authenticateCalls, 0);
      for (final row in [own, sibling]) {
        final current = (await metadata.getAccount(row.id))!;
        expect(
          jsonDecode(current.grantedScopesJson),
          scopes.where((scope) => scope != missing).toList(),
        );
        expect(current.lastAuthAt, row.lastAuthAt);
        expect(current.status, row.status);
      }
      expect(await metadata.getAccount(other.id), other);

      final service = GoogleConnectorAccountService(
        clientFactory: factory,
        metadataRepository: metadata,
        connectorRepository: ConnectorRepositoryImpl(
          db,
          metadata: metadata,
          secureAccountStore: FakeConnectorSecureAccountStore(),
        ),
        now: () => fixedTime,
      );
      final target = (await service.listAccounts()).singleWhere(
        (account) => account.id == own.id,
      );
      final access = googleConnectorProductAccess(
        grantedScopes: target.grantedScopes,
        product: GoogleConnectorProduct.calendar,
      );
      expect(refresh ? access.writeGranted : access.readGranted, isFalse);
      sdk.authenticateReply = const AuthenticationResults(
        user: GoogleSignInUserData(id: 'account-a', email: 'a@example.test'),
        authenticationTokens: AuthenticationTokenData(idToken: 'chooser-token'),
      );
      answer = (call) async => granted(call);
      final renewed = (await service.reconnect(
        await service.consentPlan(targetAccount: target),
      )).singleWhere((account) => account.id == own.id);
      expect(renewed.lastAuthAt, target.lastAuthAt);
      if (refresh) {
        expect(renewed.grantedScopes, isNot(contains(write)));
        final restored = await service.grantWriteAccess(
          product: GoogleConnectorProduct.calendar,
          plan: await service.consentPlan(
            targetAccount: renewed,
            writeProduct: GoogleConnectorProduct.calendar,
          ),
        );
        expect(
          restored.singleWhere((account) => account.id == own.id).grantedScopes,
          containsAll(scopes),
        );
      } else {
        expect(renewed.grantedScopes, containsAll(scopes));
      }
      expect(await metadata.getAccount(other.id), other);
    });
  }

  for (final complete in [true, false]) {
    test(
      'Android verifies the chooser account before publishing a grant (complete: $complete)',
      () async {
        sdk.sdkCreatesEvents = true;
        final previous = await authorize();
        final listScope =
            GoogleConnectorOperation.calendarListRead.requiredScopes.single;
        final readScope =
            GoogleConnectorOperation.calendarEventsRead.requiredScopes.single;
        sdk.authenticateReply = const AuthenticationResults(
          user: GoogleSignInUserData(id: 'account-a', email: 'a@example.test'),
          authenticationTokens: AuthenticationTokenData(
            idToken: 'chooser-token',
          ),
        );
        answer = (call) async {
          final arguments = (call.arguments as Map);
          expect(arguments['accountEmail'], identity.email);
          expect(arguments['scopes'], [readScope, listScope]);
          if (complete) return granted(call, token: 'verified-chooser-token');
          return granted(call)
            ..['grantedScopes'] = [readScope]
            ..['accessToken'] = null;
        };
        final enrollment = factory.authorize(
          operations: const [
            GoogleConnectorOperation.calendarEventsRead,
            GoogleConnectorOperation.calendarListRead,
          ],
          mode: GoogleConnectorAuthMode.interactive,
          expectedProviderAccountIdHash: identity.providerAccountIdHash,
          bindingConsent: true,
        );
        if (complete) {
          final replacement = await enrollment;
          addTearDown(replacement.close);
          expect(replacement.grantedScopes, [readScope, listScope]);
          expect(
            (await replacement.client.get(
              Uri.https('googleapis.example.test', '/new'),
            )).statusCode,
            200,
          );
          expect(
            network.headers.single['Authorization'],
            'Bearer verified-chooser-token',
          );
        } else {
          await expectLater(
            enrollment,
            throwsA(
              isA<GoogleConnectorConsentException>()
                  .having(
                    (error) => error.failure,
                    'failure',
                    GoogleConnectorConsentFailure.partialGrant,
                  )
                  .having((error) => error.missingScopes, 'missingScopes', [
                    listScope,
                  ]),
            ),
          );
          expect(
            (await previous.client.get(
              Uri.https('googleapis.example.test', '/old'),
            )).statusCode,
            200,
          );
          expect(
            network.headers.single['Authorization'],
            'Bearer cached-token',
          );
        }
        expect(
          adapter.currentIdentity?.providerAccountIdHash,
          identity.providerAccountIdHash,
        );
        previous.close();
      },
    );
  }
}
