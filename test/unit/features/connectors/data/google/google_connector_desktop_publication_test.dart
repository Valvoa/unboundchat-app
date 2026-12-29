// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_account_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/google/google_desktop_oauth.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_secret_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_scheduler.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';

import '../../../../../helpers/fake_connector_secure_account_store.dart';
import '../../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late ConnectorMetadataRepository metadata;
  late _ControlledSecrets secrets;
  late LocalDataWorkAdmissionBarrier barrier;
  late GoogleConnectorClientFactory factory;
  late GoogleConnectorAccountService service;
  var generation = 0;
  var browserCalls = 0;
  _HeldBodyClient? apiTransport;
  http.Client? overrideApiTransport;
  late GoogleDesktopOAuth oauth;
  late List<List<String>> requestedGrants;
  late String providerAccount;
  String? omittedScope;
  String? unexpectedScope;
  var cancelConsent = false;
  // Per-test answers for `grant_type=refresh_token` and the code exchange.
  Future<http.Response> Function()? refreshReply;
  Future<http.Response> Function()? codeReply;
  var refreshRequests = 0;
  late Completer<void> refreshArrived;
  setUp(() {
    refreshReply = null;
    codeReply = null;
    refreshRequests = 0;
    refreshArrived = Completer<void>();
    db = createTestDatabase();
    metadata = ConnectorMetadataRepository(db);
    secrets = _ControlledSecrets();
    barrier = LocalDataWorkAdmissionBarrier(const LocalDataIdentity.guest());
    generation = 0;
    browserCalls = 0;
    requestedGrants = [];
    providerAccount = 'synthetic-google-user';
    omittedScope = null;
    unexpectedScope = null;
    cancelConsent = false;
    apiTransport = null;
    overrideApiTransport = null;
    oauth = GoogleDesktopOAuth(
      clientId: '123-synthetic-desktop.apps.googleusercontent.com',
      httpClientFactory: () => MockClient((request) async {
        if (request.url.path == '/token') {
          if (request.bodyFields['grant_type'] == 'refresh_token') {
            refreshRequests++;
            if (!refreshArrived.isCompleted) refreshArrived.complete();
            final reply = refreshReply;
            if (reply != null) return reply();
          } else if (codeReply != null) {
            return codeReply!();
          }
          final scopes = {
            ...requestedGrants.last.where((scope) => scope != omittedScope),
            ?unexpectedScope,
          };
          return http.Response(
            jsonEncode({
              'access_token': 'synthetic-access-${++generation}',
              'refresh_token': 'synthetic-refresh',
              'token_type': 'Bearer',
              'expires_in': 3600,
              'scope': scopes.join(' '),
            }),
            200,
          );
        }
        if (request.url.path == '/revoke') return http.Response('{}', 200);
        return http.Response(
          jsonEncode({
            'sub': providerAccount,
            'email': 'synthetic@example.invalid',
            'email_verified': true,
          }),
          200,
        );
      }),
      openBrowser: (uri) async {
        browserCalls++;
        requestedGrants.add(
          uri.queryParameters['scope']!
              .split(' ')
              .where((scope) => scope.startsWith('https://'))
              .toList(),
        );
        final callback = Uri.parse(uri.queryParameters['redirect_uri']!);
        final client = http.Client();
        try {
          await client.get(
            callback.replace(
              queryParameters: {
                'state': uri.queryParameters['state']!,
                if (cancelConsent)
                  'error': 'access_denied'
                else
                  'code': 'synthetic-code',
              },
            ),
          );
        } finally {
          client.close();
        }
        return true;
      },
    );
    factory = GoogleConnectorClientFactory.forDesktop(
      database: db,
      secrets: secrets,
      metadata: metadata,
      barrier: barrier,
      identity: const LocalDataIdentity.guest(),
      httpClientFactory: () =>
          overrideApiTransport ??
          apiTransport ??
          MockClient((_) async => http.Response('{}', 200)),
      oauth: oauth,
    );
    service = GoogleConnectorAccountService(
      clientFactory: factory,
      metadataRepository: metadata,
      connectorRepository: ConnectorRepositoryImpl(
        db,
        metadata: metadata,
        secureAccountStore: secrets,
      ),
    );
  });
  tearDown(() async {
    factory.cancelOwnedWork();
    await db.close();
  });

  Future<List<String>> restartAndRead(
    ConnectorAccountSummary account,
    List<GoogleConnectorOperation> operations,
  ) async {
    final row = (await metadata.getAccount(account.id))!;
    final requests = <String>[];
    final restarted = GoogleConnectorClientFactory.forDesktop(
      database: db,
      secrets: secrets,
      metadata: metadata,
      barrier: barrier,
      identity: const LocalDataIdentity.guest(),
      oauth: oauth,
      httpClientFactory: () => MockClient((request) async {
        requests.add(request.headers['authorization']!);
        return http.Response('{}', 200);
      }),
    );
    try {
      final session = await restarted.authorize(
        operations: operations,
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: row.providerAccountIdHash,
      );
      try {
        expect(
          (await session.client.get(Uri.https('synthetic.invalid'))).statusCode,
          200,
        );
      } finally {
        session.close();
      }
    } finally {
      restarted.dispose();
    }
    return requests;
  }

  test(
    'desktop Reconnect and Enable Write retain exact grants through restart',
    () async {
      const calendar = GoogleConnectorOperation.calendarEventsWrite;
      const drive = GoogleConnectorOperation.driveFileWrite;
      const drafts = GoogleConnectorOperation.gmailDraftCreate;
      const send = GoogleConnectorOperation.gmailSend;
      const discovery = GoogleConnectorOperation.calendarListRead;
      final initial = (await service.connect()).first;
      final calendarPlan = await service.consentPlan(
        targetAccount: initial,
        writeProduct: GoogleConnectorProduct.calendar,
      );
      final calendarGrant = (await service.grantWriteAccess(
        product: GoogleConnectorProduct.calendar,
        plan: calendarPlan,
      )).first;
      final legacyScopes = [
        ...calendarGrant.grantedScopes.where(
          (scope) => !discovery.requiredScopes.contains(scope),
        ),
        ...drafts.requiredScopes,
      ];

      // Model an older persisted grant with only Gmail drafts and Calendar write.
      final legacy = (await metadata.getAccount(calendarGrant.id))!;
      await metadata.upsertAccount(
        provider: legacy.provider,
        providerAccountIdHash: legacy.providerAccountIdHash,
        displayEmail: legacy.displayEmail,
        displayName: legacy.displayName,
        grantedScopes: legacyScopes,
      );
      final target = (await service.listAccounts()).firstWhere(
        (row) => row.id == legacy.id,
      );
      final reconnect = await service.consentPlan(targetAccount: target);
      expect(reconnect.targetAccountLabel, 'synthetic@example.invalid');
      expect(reconnect.newlyRequested, [discovery]);
      expect(reconnect.retainedWrites, [drafts, calendar]);
      expect(reconnect.alreadyAllowed, containsAllInOrder([drafts, calendar]));
      final renewed = (await service.reconnect(reconnect)).first;
      expect(requestedGrants.last, reconnect.requestedScopes);
      expect(renewed.grantedScopes, reconnect.requestedScopes);

      final enableDrive = await service.consentPlan(
        targetAccount: renewed,
        writeProduct: GoogleConnectorProduct.drive,
      );
      expect(enableDrive.retainedWrites, [drafts, calendar]);
      expect(enableDrive.newlyRequested, [drive]);
      unexpectedScope = google_gmail.GmailApi.gmailSendScope;
      final upgraded = (await service.grantWriteAccess(
        product: GoogleConnectorProduct.drive,
        plan: enableDrive,
      )).first;
      expect(requestedGrants.last, enableDrive.requestedScopes);
      expect(upgraded.grantedScopes, enableDrive.requestedScopes);
      expect(upgraded.grantedScopes, isNot(containsAll(send.requiredScopes)));
      expect(await restartAndRead(upgraded, [drive, drafts, calendar]), [
        'Bearer synthetic-access-4',
      ]);
      await expectLater(
        restartAndRead(upgraded, [send]),
        throwsA(
          isA<GoogleConnectorAuthException>().having(
            (error) => error.type,
            'type',
            GoogleConnectorAuthErrorType.scopeMissing,
          ),
        ),
      );
      expect(browserCalls, 4);
    },
  );

  for (final failure in ['mismatch', 'cancel', 'partial', 'storage']) {
    test(
      'desktop $failure preserves the previous rows and token after restart',
      () async {
        final initial = (await service.connect()).first;
        final calendar = await service.consentPlan(
          targetAccount: initial,
          writeProduct: GoogleConnectorProduct.calendar,
        );
        final prior = (await service.grantWriteAccess(
          product: GoogleConnectorProduct.calendar,
          plan: calendar,
        )).first;
        final plan = await service.consentPlan(
          targetAccount: prior,
          writeProduct: GoogleConnectorProduct.drive,
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final beforeSecrets = Map<String, String>.of(secrets.values);
        final beforeRows = (await metadata.listAccounts())
            .map((row) => row.toJson())
            .toList();
        const operations = [
          GoogleConnectorOperation.driveMetadataList,
          GoogleConnectorOperation.calendarEventsWrite,
        ];
        final Matcher expected;
        switch (failure) {
          case 'mismatch':
            providerAccount = 'other-synthetic-user';
            expected = isA<GoogleConnectorConsentException>().having(
              (error) => error.failure,
              'failure',
              GoogleConnectorConsentFailure.accountMismatch,
            );
          case 'cancel':
            cancelConsent = true;
            expected = isA<GoogleConnectorAuthException>().having(
              (error) => error.type,
              'type',
              GoogleConnectorAuthErrorType.userCancelled,
            );
          case 'partial':
            omittedScope = GoogleConnectorOperation
                .calendarEventsWrite
                .requiredScopes
                .single;
            expected = isA<GoogleConnectorConsentException>().having(
              (error) => error.failure,
              'failure',
              GoogleConnectorConsentFailure.partialGrant,
            );
          case 'storage':
            secrets.failNextWrite = true;
            expected = isA<StateError>();
          default:
            throw StateError('Unexpected fixture');
        }
        await expectLater(
          service.grantWriteAccess(
            product: GoogleConnectorProduct.drive,
            plan: plan,
          ),
          throwsA(expected),
        );
        expect(secrets.values, beforeSecrets);
        expect(
          (await metadata.listAccounts()).map((row) => row.toJson()),
          beforeRows,
        );
        expect(await restartAndRead(prior, operations), [
          'Bearer synthetic-access-2',
        ]);
        expect(browserCalls, 3);
        final diagnostics = logs.join();
        expect(diagnostics, contains('event=auth.connector_action.started'));
        expect(
          diagnostics,
          contains(
            failure == 'cancel'
                ? 'event=auth.connector_action.cancelled'
                : 'event=auth.connector_action.failed',
          ),
        );
        expect(diagnostics, contains('operationId='));
        expect(diagnostics, contains('durationMs='));
        expect(diagnostics, isNot(contains('synthetic-access-')));
        expect(logs.join(), isNot(contains('synthetic@example.invalid')));
      },
    );
  }

  test(
    'a queued desktop consent plan cannot expand after overlapping publication',
    () async {
      final target = (await service.connect()).first;
      final drive = await service.consentPlan(
        targetAccount: target,
        writeProduct: GoogleConnectorProduct.drive,
      );
      final calendar = await service.consentPlan(
        targetAccount: target,
        writeProduct: GoogleConnectorProduct.calendar,
      );
      final first = service.grantWriteAccess(
        product: GoogleConnectorProduct.drive,
        plan: drive,
      );
      final stale = service.grantWriteAccess(
        product: GoogleConnectorProduct.calendar,
        plan: calendar,
      );
      final rejected = expectLater(
        stale,
        throwsA(
          isA<GoogleConnectorConsentException>().having(
            (error) => error.failure,
            'failure',
            GoogleConnectorConsentFailure.stalePlan,
          ),
        ),
      );
      await first;
      await rejected;
      expect(requestedGrants, hasLength(2));
      expect(requestedGrants.last, drive.requestedScopes);
    },
  );

  for (final closure in [
    'before callback',
    'during publication',
    'before callback with disposal',
  ]) {
    test(
      'desktop admission refusal has one correlated terminal ($closure)',
      () async {
        final closeDuringPublication = closure == 'during publication';
        final container = ProviderContainer(
          overrides: [
            googleConnectorAccountServiceProvider.overrideWithValue(service),
            connectorMetadataSyncSchedulerProvider.overrideWithValue(
              ConnectorMetadataSyncScheduler(
                metadataRepository: metadata,
                secureAccountStore: secrets,
                logger: AppLogger.instance,
                clients: const [],
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        final subscription = container.listen(
          googleConnectorSettingsControllerProvider,
          (_, _) {},
        );
        addTearDown(subscription.close);
        final controller = container.read(
          googleConnectorSettingsControllerProvider.notifier,
        );
        final original = (await service.connect()).first;
        final plan = await service.consentPlan(targetAccount: original);
        final beforeSecrets = Map<String, String>.of(secrets.values);
        final beforeRows = await metadata.listAccounts();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        if (closeDuringPublication) {
          secrets.holdWrite = true;
          final reconnect = controller.reconnect(plan);
          await secrets.writeStarted.future;
          final closing = barrier.closeAndWait();
          secrets.holdWrite = false;
          secrets.releaseWrite.complete();
          expect(await reconnect, GoogleConnectorSettingsActionResult.failed);
          await closing;
        } else {
          await barrier.closeAndWait();
          if (closure == 'before callback with disposal') factory.dispose();
          expect(
            await controller.reconnect(plan),
            GoogleConnectorSettingsActionResult.failed,
          );
        }
        expect(browserCalls, closeDuringPublication ? 2 : 1);
        expect(secrets.values, beforeSecrets);
        expect(await metadata.listAccounts(), beforeRows);
        final publication = logs.where(
          (log) => log.contains('phase=consent_publication'),
        );
        expect(publication, hasLength(2));
        expect(
          publication.first,
          contains('event=auth.connector_action.started'),
        );
        final operation = RegExp(
          r'operationId=[0-9]+',
        ).stringMatch(publication.first);
        expect(operation, isNotNull);
        expect(
          publication.last,
          contains('event=auth.connector_action.failed'),
        );
        expect(publication.last, contains(operation!));
        expect(publication.last, contains('durationMs='));
        expect(
          publication.last,
          contains('errorCode=local_data_work_admission_blocked'),
        );
        expect(
          logs.join(),
          isNot(contains('google_connector_desktop_ownership')),
        );
        expect(logs.join(), isNot(contains('phase=settings_connect')));
        expect(logs.join(), isNot(contains('synthetic-access-')));
        expect(logs.join(), isNot(contains('synthetic@example.invalid')));
      },
    );
  }

  test('one grant is stored only under its exact local Drive UUID', () async {
    final accounts = await service.connect();
    expect(accounts, hasLength(4));
    final rows = await metadata.listAccounts();
    final drive = rows.singleWhere((row) => row.provider == 'drive');
    expect(secrets.savedRefs.single.accountUuid, drive.accountUuid);
    expect(secrets.savedRefs.single.kind, ConnectorSecretKind.session);
    expect(secrets.values.values.single, contains('synthetic-access-1'));
    for (final row in rows) {
      expect(row.grantedScopesJson, isNot(contains('synthetic-access')));
      expect(row.metadata, isNot(contains('synthetic-refresh')));
    }
    await service.disconnect();
    expect(secrets.values, isEmpty);
    expect(await metadata.listAccounts(), isEmpty);
    expect(secrets.deletedAccounts, hasLength(4));
  });

  test(
    'metadata failure rolls back all new rows and the candidate token',
    () async {
      await db.customStatement(
        "CREATE TEMP TRIGGER refuse_google_account BEFORE INSERT "
        "ON connector_accounts WHEN NEW.provider = 'gmail' "
        "BEGIN SELECT RAISE(ABORT, 'synthetic metadata failure'); END;",
      );
      await expectLater(service.connect(), throwsA(anything));
      expect(await metadata.listAccounts(), isEmpty);
      expect(secrets.values, isEmpty);
      expect(secrets.savedRefs, hasLength(1));
      expect(generation, 1);
      await barrier.closeAndWait();
    },
  );

  test(
    'failed re-enrollment restores previous token and metadata exactly',
    () async {
      final target = (await service.connect()).first;
      final plan = await service.consentPlan(targetAccount: target);
      final originalSecrets = Map<String, String>.of(secrets.values);
      final originalRows = await metadata.listAccounts();
      await db.customStatement(
        "CREATE TEMP TRIGGER refuse_google_update BEFORE UPDATE "
        "ON connector_accounts WHEN NEW.provider = 'gmail' "
        "BEGIN SELECT RAISE(ABORT, 'synthetic metadata failure'); END;",
      );
      await expectLater(service.reconnect(plan), throwsA(anything));
      expect(secrets.values, originalSecrets);
      expect(generation, 2);
      expect(secrets.savedRefs, hasLength(3));
      final rows = await metadata.listAccounts();
      expect(
        [for (final row in rows) row.toJson()],
        [for (final row in originalRows) row.toJson()],
      );
      await barrier.closeAndWait();
    },
  );

  test(
    'partition close waits for actual candidate-write and rollback settlement',
    () async {
      secrets.holdWrite = true;
      final enrollment = service.connect();
      final observed = expectLater(enrollment, throwsA(anything));
      await secrets.writeStarted.future;
      var settled = false;
      final closing = barrier.closeAndWait().then((_) => settled = true);
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      secrets.releaseWrite.complete();
      await observed;
      await closing;
      expect(settled, isTrue);
      expect(secrets.values, isEmpty);
      expect(await metadata.listAccounts(), isEmpty);
    },
  );

  test(
    'failed rollback retains close debt and refuses graph reopening',
    () async {
      secrets.failDelete = true;
      await db.customStatement(
        "CREATE TEMP TRIGGER refuse_google_account BEFORE INSERT "
        "ON connector_accounts WHEN NEW.provider = 'gmail' "
        "BEGIN SELECT RAISE(ABORT, 'synthetic metadata failure'); END;",
      );
      await expectLater(service.connect(), throwsA(anything));
      expect(secrets.values, isNotEmpty);
      expect(await metadata.listAccounts(), isEmpty);
      await expectLater(
        barrier.closeAndWait(),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      expect(
        () => barrier.open(const LocalDataIdentity.guest()),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
    },
  );

  test(
    'partition close joins response-body cancellation after headers return',
    () async {
      await service.connect();
      final row = (await metadata.listAccounts()).first;
      final transport = apiTransport = _HeldBodyClient();
      final session = await factory.authorize(
        operations: [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: row.providerAccountIdHash,
      );
      final response = await session.client.send(
        http.Request('GET', Uri.https('synthetic.invalid', '/unused')),
      );
      final errors = <Object>[];
      final subscription = response.stream.listen((_) {}, onError: errors.add);
      await transport.listened.future;
      var settled = false;
      final closing = barrier.closeAndWait().then((_) => settled = true);
      await transport.cancelStarted.future;
      expect(settled, isFalse);
      transport.releaseCancel.complete();
      await closing;
      expect(transport.closed, isTrue);
      expect(transport.cancellationSettled, isTrue);
      await subscription.cancel();
      session.close();
    },
  );

  test(
    'disconnect joins active response cancellation before deleting local grant',
    () async {
      await service.connect();
      final row = (await metadata.listAccounts()).first;
      final transport = apiTransport = _HeldBodyClient();
      final session = await factory.authorize(
        operations: [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: row.providerAccountIdHash,
      );
      final response = await session.client.send(
        http.Request('GET', Uri.https('synthetic.invalid', '/unused')),
      );
      final subscription = response.stream.listen(
        (_) {},
        onError: (Object error) {},
      );
      await transport.listened.future;
      var settled = false;
      final disconnect = service.disconnect().then((_) => settled = true);
      await transport.cancelStarted.future;
      expect(settled, isFalse);
      expect(secrets.values, isNotEmpty);
      transport.releaseCancel.complete();
      await disconnect;
      expect(transport.cancellationSettled, isTrue);
      expect(secrets.values, isEmpty);
      expect(await metadata.listAccounts(), isEmpty);
      await subscription.cancel();
      session.close();
    },
  );

  for (final disconnect in [false, true]) {
    test('${disconnect ? 'disconnect' : 'partition close'} joins an unconsumed '
        'body and refuses late upstream attachment', () async {
      await service.connect();
      final row = (await metadata.listAccounts()).first;
      final transport = apiTransport = _HeldBodyClient();
      addTearDown(() {
        if (!transport.releaseCancel.isCompleted) {
          transport.releaseCancel.complete();
        }
      });
      final session = await factory.authorize(
        operations: [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: row.providerAccountIdHash,
      );
      final response = await session.client.send(
        http.Request('GET', Uri.https('synthetic.invalid', '/unused')),
      );
      // No caller has listened: the actual body must already be owned/paused.
      await transport.listened.future.timeout(const Duration(seconds: 2));
      expect(transport.listenCount, 1);
      expect(transport.resumeCount, 0);
      var settled = false;
      final closing =
          (disconnect ? service.disconnect() : barrier.closeAndWait()).then(
            (_) => settled = true,
          );
      await transport.cancelStarted.future.timeout(const Duration(seconds: 2));
      expect(settled, isFalse);
      expect(secrets.values, isNotEmpty);
      final errors = <Object>[];
      final outputDone = Completer<void>();
      final lateSubscription = response.stream.listen(
        (_) {},
        onError: errors.add,
        onDone: outputDone.complete,
      );
      expect(transport.listenCount, 1);
      expect(transport.resumeCount, 0);
      transport.releaseCancel.complete();
      await closing.timeout(const Duration(seconds: 2));
      await outputDone.future.timeout(const Duration(seconds: 2));
      expect(transport.cancellationSettled, isTrue);
      expect(
        errors,
        contains(isA<GoogleConnectorOperationCancelledException>()),
      );
      if (disconnect) expect(secrets.values, isEmpty);
      await lateSubscription.cancel();
      session.close();
    });
  }

  test('partition close joins a paused consumer body', () async {
    await service.connect();
    final row = (await metadata.listAccounts()).first;
    final transport = apiTransport = _HeldBodyClient();
    addTearDown(() {
      if (!transport.releaseCancel.isCompleted) {
        transport.releaseCancel.complete();
      }
    });
    final session = await factory.authorize(
      operations: [GoogleConnectorOperation.driveMetadataList],
      mode: GoogleConnectorAuthMode.passive,
      expectedProviderAccountIdHash: row.providerAccountIdHash,
    );
    final response = await session.client.send(
      http.Request('GET', Uri.https('synthetic.invalid', '/unused')),
    );
    final subscription = response.stream.listen(
      (_) {},
      onError: (Object error) {},
    );
    subscription.pause();
    var settled = false;
    final closing = barrier.closeAndWait().then((_) => settled = true);
    await transport.cancelStarted.future.timeout(const Duration(seconds: 2));
    expect(settled, isFalse);
    transport.releaseCancel.complete();
    await closing.timeout(const Duration(seconds: 2));
    expect(transport.cancellationSettled, isTrue);
    await subscription.cancel();
    session.close();
  });

  test(
    'passive expired grant refresh is persisted to the same UUID without consent',
    () async {
      await service.connect();
      final key = secrets.values.keys.single;
      final encoded = jsonDecode(secrets.values[key]!) as Map<String, dynamic>;
      (encoded['credentials']['accessToken']
          as Map<String, dynamic>)['expiry'] = DateTime.now()
          .toUtc()
          .subtract(const Duration(seconds: 1))
          .toIso8601String();
      secrets.values[key] = jsonEncode(encoded);
      final row = (await metadata.listAccounts()).first;
      final restored = GoogleConnectorClientFactory.forDesktop(
        database: db,
        secrets: secrets,
        metadata: metadata,
        barrier: barrier,
        identity: const LocalDataIdentity.guest(),
        oauth: oauth,
        httpClientFactory: () =>
            MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(restored.cancelOwnedWork);
      final session = await restored.authorize(
        operations: [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: row.providerAccountIdHash,
      );
      session.close();
      expect(browserCalls, 1);
      expect(generation, 2);
      expect(secrets.values.keys, [key]);
      expect(secrets.values[key], contains('synthetic-access-2'));
    },
  );

  test(
    'concurrent desktop 401s join one persisted refresh before exact-token replay',
    () async {
      await service.connect();
      final row = (await metadata.listAccounts()).first;
      final transport = _ReplayClient(2);
      overrideApiTransport = transport;
      final session = await factory.authorize(
        operations: [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: row.providerAccountIdHash,
      );
      addTearDown(session.close);
      secrets.holdWrite = true;
      final first = session.client.send(
        http.Request('GET', Uri.https('synthetic.invalid', '/first')),
      );
      final second = session.client.send(
        http.Request('GET', Uri.https('synthetic.invalid', '/second')),
      );
      await transport.originalsEntered.future;
      await secrets.writeStarted.future;
      expect(transport.headers, [
        'Bearer synthetic-access-1',
        'Bearer synthetic-access-1',
      ]);
      expect(
        generation,
        2,
        reason: 'Same client401s share the actual one refresh',
      );
      secrets.holdWrite = false;
      secrets.releaseWrite.complete();
      final responses = await Future.wait([first, second]);
      for (final response in responses) {
        expect(response.statusCode, 200);
        await response.stream.drain<void>();
      }
      expect(transport.headers, [
        'Bearer synthetic-access-1',
        'Bearer synthetic-access-1',
        'Bearer synthetic-access-2',
        'Bearer synthetic-access-2',
      ]);
      expect(generation, 2);
      expect(browserCalls, 1, reason: 'A 401 may never open consent');
      expect(secrets.values.values.single, contains('synthetic-access-2'));
      expect(
        (await metadata.listAccounts())
            .map((r) => r.providerAccountIdHash)
            .toSet(),
        {row.providerAccountIdHash},
      );
    },
  );

  test(
    'partition close joins held401 credential publication and exact rollback before zero replay',
    () async {
      await service.connect();
      final original = Map<String, String>.of(secrets.values);
      final row = (await metadata.listAccounts()).first;
      final transport = _ReplayClient(1);
      overrideApiTransport = transport;
      final session = await factory.authorize(
        operations: [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: row.providerAccountIdHash,
      );
      addTearDown(session.close);
      secrets.holdWrite = true;
      final sending = session.client.send(
        http.Request('GET', Uri.https('synthetic.invalid', '/first')),
      );
      final refused = expectLater(
        sending,
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      await secrets.writeStarted.future;
      var retired = false;
      final closing = barrier.closeAndWait().then((_) {
        retired = true;
      });
      expect(retired, isFalse);
      expect(transport.headers, ['Bearer synthetic-access-1']);
      secrets.holdWrite = false;
      secrets.releaseWrite.complete();
      await refused;
      await closing;
      expect(transport.headers, [
        'Bearer synthetic-access-1',
      ], reason: 'Departed publication cannot replay');
      expect(
        secrets.values,
        original,
        reason: 'Actual existing credential rollback joins',
      );
      expect(browserCalls, 1);
    },
  );

  test(
    'A to A graph replacement refuses stale authorization before effects',
    () async {
      await service.connect();
      final before = Map<String, String>.of(secrets.values);
      await barrier.closeAndWait();
      barrier.open(const LocalDataIdentity.guest());
      await expectLater(
        service.connect(),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(browserCalls, 1);
      expect(secrets.values, before);
    },
  );

  test(
    'passive factory restore requires exact account hash and never opens browser',
    () async {
      final connected = await service.connect();
      final row = await metadata.getAccountByUuid(connected.first.accountUuid);
      final restored = GoogleConnectorClientFactory.forDesktop(
        database: db,
        secrets: secrets,
        metadata: metadata,
        barrier: barrier,
        identity: const LocalDataIdentity.guest(),
        oauth: oauth,
        httpClientFactory: () =>
            MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(restored.cancelOwnedWork);
      final session = await restored.authorize(
        operations: [GoogleConnectorOperation.driveMetadataList],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: row!.providerAccountIdHash,
      );
      session.close();
      expect(browserCalls, 1);
      await expectLater(
        restored.authorize(
          operations: [GoogleConnectorOperation.driveMetadataList],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: 'a' * 64,
        ),
        throwsA(isA<GoogleConnectorAuthException>()),
      );
      expect(browserCalls, 1);
    },
  );

  group('Google refuses the saved desktop grant', () {
    const refusal = '{"error":"invalid_grant"}';
    const notConnected = GoogleConnectorAuthErrorType.notConnected;
    const drive = [GoogleConnectorOperation.driveMetadataList];

    Future<http.Response> answer(int status, String body) async =>
        http.Response(body, status);

    void editStoredSecret(void Function(Map<String, dynamic>) edit) {
      final key = secrets.values.keys.single;
      final secret = jsonDecode(secrets.values[key]!) as Map<String, dynamic>;
      edit(secret);
      secrets.values[key] = jsonEncode(secret);
    }

    void expireStoredAccess() => editStoredSecret((secret) {
      (secret['credentials']['accessToken']
          as Map<String, dynamic>)['expiry'] = DateTime.now()
          .toUtc()
          .subtract(const Duration(seconds: 1))
          .toIso8601String();
    });

    Future<Map<int, Map<String, dynamic>>> rows() async => {
      for (final row in await metadata.listAccounts()) row.id: row.toJson(),
    };

    Future<String> driveHash() async => (await metadata.listAccounts())
        .singleWhere((row) => row.provider == 'drive')
        .providerAccountIdHash;

    GoogleConnectorClientFactory restart() {
      final restarted = GoogleConnectorClientFactory.forDesktop(
        database: db,
        secrets: secrets,
        metadata: metadata,
        barrier: barrier,
        identity: const LocalDataIdentity.guest(),
        oauth: oauth,
        httpClientFactory: () =>
            MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(restarted.cancelOwnedWork);
      return restarted;
    }

    Future<GoogleConnectorAuthorizedSession> passive(
      GoogleConnectorClientFactory owner,
      String hash,
    ) => owner.authorize(
      operations: drive,
      mode: GoogleConnectorAuthMode.passive,
      expectedProviderAccountIdHash: hash,
    );

    // A setUp-factory session whose first API answer is 401.
    Future<GoogleConnectorAuthorizedSession> openReplaySession(
      String hash,
    ) async {
      overrideApiTransport = _ReplayClient(1);
      final session = await passive(factory, hash);
      addTearDown(session.close);
      return session;
    }

    Future<http.StreamedResponse> sendApi(
      GoogleConnectorAuthorizedSession session,
    ) => session.client.send(
      http.Request('GET', Uri.https('synthetic.invalid', '/api')),
    );

    Matcher authError(GoogleConnectorAuthErrorType type) =>
        isA<GoogleConnectorAuthException>().having(
          (error) => error.type,
          'type',
          type,
        );

    List<String> captureLogs() {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      return logs;
    }

    List<String> marking(List<String> logs) => logs
        .where((line) => line.contains('phase=desktop_grant_refused'))
        .toList();

    String operationOf(String line) =>
        RegExp(r'operationId=[0-9]+').stringMatch(line)!;

    // The single started/ok pair of one marking operation; returns `ok`.
    String okLine(List<String> logs) {
      final lines = marking(logs);
      expect(lines, hasLength(2));
      expect(lines.first, contains('event=auth.connector_action.started'));
      expect(lines.last, contains('event=auth.connector_action.ok'));
      expect(operationOf(lines.last), operationOf(lines.first));
      expect(lines.last, contains('durationMs='));
      return lines.last;
    }

    Future<void> expectMarked(Map<int, Map<String, dynamic>> before) async {
      final after = await rows();
      expect(after.keys, unorderedEquals(before.keys));
      expect(after, hasLength(4));
      for (final id in before.keys) {
        expect(after[id]!['status'], ConnectorAccountStatuses.authRequired);
        expect(after[id]!['lastErrorType'], 'not_connected');
        for (final field in [
          'provider',
          'providerAccountIdHash',
          'lastAuthAt',
          'grantedScopesJson',
          'disconnectedAt',
        ]) {
          expect(after[id]![field], before[id]![field], reason: field);
        }
      }
    }

    test('A1 refusal after restart marks the account', () async {
      await service.connect();
      final hash = await driveHash();
      expireStoredAccess();
      final before = await rows();
      final secret = Map<String, String>.of(secrets.values);
      refreshReply = () => answer(400, refusal);
      await expectLater(
        passive(restart(), hash),
        throwsA(authError(notConnected)),
      );
      expect(refreshRequests, 1);
      await expectMarked(before);
      expect(secrets.values, secret);
    });

    test('A2 API 401 then refusal marks the account', () async {
      await service.connect();
      final session = await openReplaySession(await driveHash());
      final before = await rows();
      final secret = Map<String, String>.of(secrets.values);
      refreshReply = () => answer(400, refusal);
      await expectLater(sendApi(session), throwsA(authError(notConnected)));
      expect(refreshRequests, 1);
      await expectMarked(before);
      expect(secrets.values, secret);
    });

    for (final (name, reply, type) in [
      (
        '401 invalid_grant',
        () => answer(401, refusal),
        GoogleConnectorAuthErrorType.notConnected,
      ),
      (
        '401 {}',
        () => answer(401, '{}'),
        GoogleConnectorAuthErrorType.notConnected,
      ),
      (
        '401 empty body',
        () => answer(401, ''),
        GoogleConnectorAuthErrorType.providerError,
      ),
      for (final status in [400, 401])
        for (final category in ['invalid_client', 'unauthorized_client'])
          (
            '$status $category',
            () => answer(status, jsonEncode({'error': category})),
            GoogleConnectorAuthErrorType.authUnavailable,
          ),
      (
        '400 invalid_request',
        () => answer(400, '{"error":"invalid_request"}'),
        GoogleConnectorAuthErrorType.providerError,
      ),
      (
        '500',
        () => answer(500, refusal),
        GoogleConnectorAuthErrorType.transientNetwork,
      ),
      (
        '429',
        () => answer(429, refusal),
        GoogleConnectorAuthErrorType.transientNetwork,
      ),
      (
        'network failure',
        () async => throw http.ClientException('synthetic'),
        GoogleConnectorAuthErrorType.transientNetwork,
      ),
    ]) {
      test('B1 refresh answer $name marks nothing', () async {
        await service.connect();
        final hash = await driveHash();
        expireStoredAccess();
        final before = await rows();
        final secret = Map<String, String>.of(secrets.values);
        refreshReply = reply;
        final logs = captureLogs();
        await expectLater(passive(restart(), hash), throwsA(authError(type)));
        expect(refreshRequests, 1);
        expect(await rows(), before);
        expect(secrets.values, secret);
        expect(marking(logs), isEmpty);
      });
    }

    for (final variant in ['no refresh token', 'other client', 'other hash']) {
      test('B2 $variant fails before any refresh request', () async {
        await service.connect();
        final hash = await driveHash();
        expireStoredAccess();
        if (variant == 'no refresh token') {
          editStoredSecret(
            (secret) => (secret['credentials'] as Map<String, dynamic>).remove(
              'refreshToken',
            ),
          );
        } else if (variant == 'other client') {
          editStoredSecret(
            (secret) => secret['clientId'] =
                '456-other-desktop.apps.googleusercontent.com',
          );
        }
        final before = await rows();
        final secret = Map<String, String>.of(secrets.values);
        refreshReply = () => answer(400, refusal);
        final logs = captureLogs();
        await expectLater(
          passive(restart(), variant == 'other hash' ? 'a' * 64 : hash),
          throwsA(authError(notConnected)),
        );
        expect(refreshRequests, 0);
        expect(await rows(), before);
        expect(secrets.values, secret);
        expect(marking(logs), isEmpty);
      });
    }

    for (final refused in [false, true]) {
      test(
        'B3 API 401 then refresh ${refused ? '401 {}' : '200'} marks nothing',
        () async {
          await service.connect();
          final session = await openReplaySession(await driveHash());
          final before = await rows();
          final logs = captureLogs();
          if (refused) {
            refreshReply = () => answer(401, '{}');
            await expectLater(
              sendApi(session),
              throwsA(authError(notConnected)),
            );
          } else {
            final response = await sendApi(session);
            expect(response.statusCode, 200);
            await response.stream.drain<void>();
          }
          expect(refreshRequests, 1);
          expect(await rows(), before);
          expect(marking(logs), isEmpty);
        },
      );
    }

    test('B4 code exchange invalid_grant on Reconnect marks nothing', () async {
      final target = (await service.connect()).first;
      final plan = await service.consentPlan(targetAccount: target);
      final before = await rows();
      final secret = Map<String, String>.of(secrets.values);
      codeReply = () => answer(400, refusal);
      final logs = captureLogs();
      await expectLater(
        service.reconnect(plan),
        throwsA(authError(notConnected)),
      );
      expect(refreshRequests, 0);
      expect(await rows(), before);
      expect(secrets.values, secret);
      expect(marking(logs), isEmpty);
    });

    // B5: another factory's Reconnect replaces the stored refresh token, then
    // the first factory's API 401 gets Google's refusal for its old one.
    Future<List<String>> refuseReplacedGrant() async {
      final target = (await service.connect()).first;
      final session = await openReplaySession(await driveHash());
      final other = restart();
      final otherService = GoogleConnectorAccountService(
        clientFactory: other,
        metadataRepository: metadata,
        connectorRepository: ConnectorRepositoryImpl(
          db,
          metadata: metadata,
          secureAccountStore: secrets,
        ),
      );
      final plan = await otherService.consentPlan(targetAccount: target);
      codeReply = () async => http.Response(
        jsonEncode({
          'access_token': 'synthetic-access-${++generation}',
          'refresh_token': 'synthetic-refresh-replaced',
          'token_type': 'Bearer',
          'expires_in': 3600,
          'scope': requestedGrants.last.join(' '),
        }),
        200,
      );
      await otherService.reconnect(plan);
      codeReply = null;
      expect(secrets.values.values.single, contains('refresh-replaced'));
      final before = await rows();
      final secret = Map<String, String>.of(secrets.values);
      refreshReply = () => answer(400, refusal);
      final logs = captureLogs();
      await expectLater(sendApi(session), throwsA(authError(notConnected)));
      expect(refreshRequests, 1);
      expect(await rows(), before);
      for (final row in before.values) {
        expect(row['status'], ConnectorAccountStatuses.connected);
      }
      expect(secrets.values, secret);
      return logs;
    }

    test('B5 refusal of a grant replaced by another factory', () async {
      await refuseReplacedGrant();
    });

    test('C2 refusal of a replaced grant logs grant_not_current', () async {
      expect(
        okLine(await refuseReplacedGrant()),
        allOf(contains('rowCount=0'), contains('reason=grant_not_current')),
      );
    });

    test('B6 partition close while the refresh answer is held', () async {
      await service.connect();
      final hash = await driveHash();
      expireStoredAccess();
      final before = await rows();
      final secret = Map<String, String>.of(secrets.values);
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      refreshReply = () async {
        await release.future;
        return http.Response(refusal, 400);
      };
      final logs = captureLogs();
      final call = expectLater(passive(restart(), hash), throwsA(anything));
      await refreshArrived.future;
      final closing = barrier.closeAndWait();
      release.complete();
      await call;
      await closing;
      expect(await rows(), before);
      expect(secrets.values, secret);
      for (final line in marking(logs)) {
        expect(line, isNot(contains('event=auth.connector_action.ok')));
        expect(line, isNot(contains('event=auth.connector_action.failed')));
      }
    });

    test('C1 the marking logs one correlated operation', () async {
      await service.connect();
      final hash = await driveHash();
      expireStoredAccess();
      refreshReply = () => answer(400, refusal);
      final accounts = await metadata.listAccounts();
      final logs = captureLogs();
      await expectLater(
        passive(restart(), hash),
        throwsA(authError(notConnected)),
      );
      final ok = okLine(logs);
      expect(ok, contains('rowCount=4'));
      expect(ok, isNot(contains('reason=')));
      for (final line in marking(logs)) {
        for (final canary in [
          'synthetic-access-',
          'synthetic-refresh',
          'synthetic@example.invalid',
          hash,
          oauth.clientId,
          for (final account in accounts) account.accountUuid,
        ]) {
          expect(line, isNot(contains(canary)));
        }
      }
    });

    test('C2 rows removed before the refusal: none is created', () async {
      await service.connect();
      final session = await openReplaySession(await driveHash());
      await db.delete(db.connectorAccounts).go();
      refreshReply = () => answer(400, refusal);
      final logs = captureLogs();
      await expectLater(sendApi(session), throwsA(authError(notConnected)));
      expect(await metadata.listAccounts(), isEmpty);
      expect(
        okLine(logs),
        allOf(contains('rowCount=0'), contains('reason=account_missing')),
      );
    });

    test('C2 rows already auth_required stay unchanged', () async {
      await service.connect();
      final session = await openReplaySession(await driveHash());
      for (final row in await metadata.listAccounts()) {
        await metadata.updateAccountStatus(
          accountId: row.id,
          status: ConnectorAccountStatuses.authRequired,
          lastErrorType: 'not_connected',
        );
      }
      final before = await rows();
      refreshReply = () => answer(400, refusal);
      final logs = captureLogs();
      await expectLater(sendApi(session), throwsA(authError(notConnected)));
      expect(await rows(), before);
      expect(
        okLine(logs),
        allOf(contains('rowCount=0'), isNot(contains('reason='))),
      );
    });

    test('C3 a failed row write rolls the whole marking back', () async {
      await service.connect();
      final hash = await driveHash();
      expireStoredAccess();
      final before = await rows();
      final secret = Map<String, String>.of(secrets.values);
      await db.customStatement(
        "CREATE TEMP TRIGGER refuse_contacts BEFORE UPDATE OF status "
        "ON connector_accounts WHEN NEW.provider = 'contacts' "
        "AND NEW.status = 'auth_required' "
        "BEGIN SELECT RAISE(ABORT, 'synthetic'); END",
      );
      refreshReply = () => answer(400, refusal);
      final logs = captureLogs();
      await expectLater(
        passive(restart(), hash),
        throwsA(authError(notConnected)),
      );
      expect(await rows(), before);
      expect(secrets.values, secret);
      final lines = marking(logs);
      expect(lines, contains(contains('event=auth.connector_action.failed')));
      expect(
        lines,
        isNot(contains(contains('event=auth.connector_action.ok'))),
      );
    });

    test('C4 partition close at the marking point cancels it', () async {
      await service.connect();
      final session = await openReplaySession(await driveHash());
      final before = await rows();
      final secret = Map<String, String>.of(secrets.values);
      refreshReply = () => answer(400, refusal);
      secrets.holdRead = true;
      addTearDown(() {
        if (!secrets.releaseRead.isCompleted) secrets.releaseRead.complete();
      });
      final logs = captureLogs();
      final failed = expectLater(
        sendApi(session),
        throwsA(
          anyOf(
            isA<LocalDataWorkAdmissionException>(),
            isA<GoogleConnectorOperationCancelledException>(),
          ),
        ),
      );
      await secrets.readStarted.future;
      expect(
        marking(logs).single,
        contains('event=auth.connector_action.started'),
      );
      final closing = barrier.closeAndWait();
      secrets.releaseRead.complete();
      await failed;
      await closing;
      expect(await rows(), before);
      expect(secrets.values, secret);
      final lines = marking(logs);
      expect(
        lines,
        contains(contains('event=auth.connector_action.cancelled')),
      );
      for (final line in lines) {
        expect(line, isNot(contains('event=auth.connector_action.ok')));
        expect(line, isNot(contains('event=auth.connector_action.failed')));
      }
    });

    test('C5 a queued Reconnect runs after the marking', () async {
      await service.connect();
      // Timestamps have second resolution: move the original authorization
      // back so the Reconnect's lastAuthAt is strictly newer.
      for (final row in await metadata.listAccounts()) {
        await metadata.updateAccountStatus(
          accountId: row.id,
          status: ConnectorAccountStatuses.connected,
          lastAuthAt: DateTime.now().subtract(const Duration(hours: 1)),
        );
      }
      final target = (await service.listAccounts()).firstWhere(
        (account) => account.provider == ConnectorProviderType.googleDrive,
      );
      final plan = await service.consentPlan(targetAccount: target);
      final session = await openReplaySession(await driveHash());
      final authorizedBefore = {
        for (final row in await metadata.listAccounts()) row.id: row.lastAuthAt,
      };
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      refreshReply = () async {
        await release.future;
        return http.Response(refusal, 400);
      };
      final browserBefore = browserCalls;
      int? browserCallsAtOk;
      AppLogger.instance.installSessionSink((line) {
        if (line.contains('phase=desktop_grant_refused') &&
            line.contains('event=auth.connector_action.ok')) {
          browserCallsAtOk = browserCalls;
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      final sending = expectLater(
        sendApi(session),
        throwsA(authError(notConnected)),
      );
      await refreshArrived.future;
      final reconnect = service.reconnect(plan);
      release.complete();
      await sending;
      await reconnect;
      expect(browserCallsAtOk, browserBefore);
      expect(browserCalls, browserBefore + 1);
      final after = await metadata.listAccounts();
      expect(
        after.map((row) => row.id),
        unorderedEquals(authorizedBefore.keys),
      );
      for (final row in after) {
        expect(row.status, ConnectorAccountStatuses.connected);
        expect(row.lastErrorType, isNull);
        expect(row.lastAuthAt!.isAfter(authorizedBefore[row.id]!), isTrue);
      }
    });

    test(
      'C6 the next app start sends no refresh for the marked account',
      () async {
        await service.connect();
        final hash = await driveHash();
        expireStoredAccess();
        refreshReply = () => answer(400, refusal);
        await expectLater(
          passive(restart(), hash),
          throwsA(authError(notConnected)),
        );
        final marked = await rows();
        expect(refreshRequests, 1);
        await expectLater(
          passive(restart(), hash),
          throwsA(authError(notConnected)),
        );
        expect(refreshRequests, 1);
        expect(await rows(), marked);
        for (final row in marked.values) {
          expect(row['status'], ConnectorAccountStatuses.authRequired);
        }
      },
    );
  });
}

class _ControlledSecrets extends FakeConnectorSecureAccountStore {
  bool holdWrite = false;
  bool failDelete = false;
  bool failNextWrite = false;
  final writeStarted = Completer<void>();
  final releaseWrite = Completer<void>();

  /// Holds only the next read once armed.
  bool holdRead = false;
  final readStarted = Completer<void>();
  final releaseRead = Completer<void>();
  @override
  Future<String?> read(ConnectorSecretRef ref) async {
    if (holdRead) {
      holdRead = false;
      readStarted.complete();
      await releaseRead.future;
    }
    return super.read(ref);
  }

  @override
  Future<void> save(ConnectorSecretRef ref, String value) async {
    await super.save(ref, value);
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('synthetic storage failure after write');
    }
    if (holdWrite) {
      writeStarted.complete();
      await releaseWrite.future;
    }
  }

  @override
  Future<void> delete(ConnectorSecretRef ref) async {
    if (failDelete) throw StateError('synthetic secure rollback failure');
    await super.delete(ref);
  }
}

class _HeldBodyClient extends http.BaseClient {
  final listened = Completer<void>();
  final cancelStarted = Completer<void>();
  final releaseCancel = Completer<void>();
  bool closed = false;
  bool cancellationSettled = false;
  int listenCount = 0;
  int resumeCount = 0;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = StreamController<List<int>>(
      onListen: () {
        listenCount++;
        listened.complete();
      },
      onResume: () {
        resumeCount++;
      },
      onCancel: () async {
        cancelStarted.complete();
        await releaseCancel.future;
        cancellationSettled = true;
      },
    );
    return http.StreamedResponse(body.stream, 200);
  }

  @override
  void close() {
    closed = true;
  }
}

class _ReplayClient extends http.BaseClient {
  _ReplayClient(this.originalCount);
  final int originalCount;
  final headers = <String>[];
  final originalsEntered = Completer<void>();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await request.finalize().drain<void>();
    final header = request.headers['Authorization']!;
    headers.add(header);
    if (headers.length == originalCount) {
      originalsEntered.complete();
    }
    return http.StreamedResponse(
      const Stream<List<int>>.empty(),
      header == 'Bearer synthetic-access-1' ? 401 : 200,
    );
  }
}
