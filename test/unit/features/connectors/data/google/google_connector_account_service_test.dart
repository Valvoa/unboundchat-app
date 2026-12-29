// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:googleapis/people/v1.dart' as google_people;
import 'package:http/http.dart' as http;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_account_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_secure_account_store.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_secret_models.dart';

import '../../../../../helpers/fake_connector_secure_account_store.dart';
import '../../../../../helpers/test_database.dart';

void main() {
  group('GoogleConnectorAccountService', () {
    final fixedNow = DateTime(2026, 6, 24, 11, 30);
    final expectedAccountHash = _hashGoogleAccountId('google-user-1');
    const expectedScopes = [
      google_drive.DriveApi.driveMetadataReadonlyScope,
      google_drive.DriveApi.driveReadonlyScope,
      google_gmail.GmailApi.gmailMetadataScope,
      google_gmail.GmailApi.gmailReadonlyScope,
      google_calendar.CalendarApi.calendarEventsReadonlyScope,
      google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
      google_people.PeopleServiceApi.contactsReadonlyScope,
    ];

    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late FakeConnectorSecureAccountStore secureAccountStore;
    late ConnectorRepositoryImpl connectorRepository;
    late _FakeGoogleSignInAdapter signInAdapter;
    late List<_QueueHttpClient> httpClients;
    late GoogleConnectorClientFactory clientFactory;
    late GoogleConnectorAccountService service;

    setUp(() {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      secureAccountStore = FakeConnectorSecureAccountStore();
      connectorRepository = ConnectorRepositoryImpl(
        db,
        metadata: metadataRepository,
        secureAccountStore: secureAccountStore,
      );
      signInAdapter = _FakeGoogleSignInAdapter();
      httpClients = <_QueueHttpClient>[];
      clientFactory = GoogleConnectorClientFactory(
        signInAdapter: signInAdapter,
        httpClientFactory: () {
          final client = _QueueHttpClient();
          httpClients.add(client);
          return client;
        },
      );
      service = GoogleConnectorAccountService(
        clientFactory: clientFactory,
        metadataRepository: metadataRepository,
        connectorRepository: connectorRepository,
        now: () => fixedNow,
      );
    });

    tearDown(() async {
      await db.close();
    });

    test('exposes provider and settings flow constants', () {
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          connectorSecureAccountStoreProvider.overrideWithValue(
            secureAccountStore,
          ),
          googleConnectorClientFactoryProvider.overrideWithValue(clientFactory),
        ],
      );
      addTearDown(container.dispose);

      expect(googleConnectorSettingsOperations, const [
        GoogleConnectorOperation.driveMetadataList,
        GoogleConnectorOperation.driveContentRead,
        GoogleConnectorOperation.gmailMetadataList,
        GoogleConnectorOperation.gmailContentRead,
        GoogleConnectorOperation.calendarEventsRead,
        GoogleConnectorOperation.calendarListRead,
        GoogleConnectorOperation.contactsRead,
      ]);
      expect(
        googleConnectorSettingsOperations.any(
          (operation) => operation.isWriteOrSend,
        ),
        isFalse,
        reason: 'Connect must never bundle write or send scopes.',
      );
      expect(googleConnectorAccountProviderTypes, const [
        ConnectorProviderType.googleDrive,
        ConnectorProviderType.gmail,
        ConnectorProviderType.googleCalendar,
        ConnectorProviderType.googleContacts,
      ]);
      expect(
        container.read(googleConnectorAccountServiceProvider),
        isA<GoogleConnectorAccountService>(),
      );
    });

    test(
      'connect upserts Google connector rows with safe account info',
      () async {
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer prompted-token',
        });

        final summaries = await service.connect();
        final rawRows = await db.select(db.connectorAccounts).get();
        final rawRowsByProvider = {
          for (final row in rawRows) row.provider: row,
        };

        expect(summaries.map((summary) => summary.provider), const [
          ConnectorProviderType.googleDrive,
          ConnectorProviderType.gmail,
          ConnectorProviderType.googleCalendar,
          ConnectorProviderType.googleContacts,
        ]);
        expect(summaries.map((summary) => summary.status).toSet(), {
          ConnectorAccountStatus.connected,
        });
        expect(summaries.map((summary) => summary.displayEmail).toSet(), {
          'person@example.test',
        });
        expect(summaries.map((summary) => summary.displayName).toSet(), {
          'Example Person',
        });
        expect(summaries.map((summary) => summary.grantedScopes).toSet(), {
          expectedScopes,
        });
        expect(summaries.map((summary) => summary.lastAuthAt).toSet(), {
          fixedNow,
        });
        expect(
          summaries.every((summary) => summary.disconnectedAt == null),
          true,
        );
        expect(rawRows, hasLength(4));
        expect(rawRowsByProvider.keys, {
          'drive',
          'gmail',
          'calendar',
          'contacts',
        });
        expect(
          rawRowsByProvider.values
              .map((row) => row.providerAccountIdHash)
              .toSet(),
          {expectedAccountHash},
        );
        expect(
          rawRowsByProvider.values.map((row) => row.displayEmail).toSet(),
          {'person@example.test'},
        );
        expect(
          rawRowsByProvider.values.map(
            (row) => jsonDecode(row.grantedScopesJson),
          ),
          everyElement(expectedScopes),
        );
        expect(secureAccountStore.values, isEmpty);
        expect(httpClients.single.closed, isTrue);
        expect(signInAdapter.authenticateScopeHints.single, expectedScopes);
        expect(
          signInAdapter.authorizationRequests.single.scopes,
          expectedScopes,
        );
        expect(
          signInAdapter.authorizationRequests.single.promptIfNecessary,
          isTrue,
        );
      },
    );

    test(
      'reconnect updates an existing auth-required disconnected row',
      () async {
        final disconnectedAt = DateTime.utc(2026, 6, 20, 8);
        final existing = await metadataRepository.upsertAccount(
          accountUuid: 'existing-gmail-account',
          provider: ConnectorProviderType.gmail.storageValue,
          providerAccountIdHash: expectedAccountHash,
          displayEmail: 'old@example.test',
          displayName: 'Old Person',
          status: ConnectorAccountStatuses.authRequired,
          grantedScopes: const ['old.scope'],
          lastErrorType: 'scope_missing',
          lastAuthAt: DateTime.utc(2026, 6, 19),
          disconnectedAt: disconnectedAt,
        );
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer reconnect-token',
        });

        final summaries = await service.connect();
        final gmail = summaries.singleWhere(
          (summary) => summary.provider == ConnectorProviderType.gmail,
        );
        final rawExisting = await metadataRepository.getAccount(
          existing.id,
          includeDisconnected: true,
        );

        expect(gmail.id, existing.id);
        expect(gmail.accountUuid, 'existing-gmail-account');
        expect(gmail.status, ConnectorAccountStatus.connected);
        expect(gmail.displayEmail, 'person@example.test');
        expect(gmail.displayName, 'Example Person');
        expect(gmail.grantedScopes, expectedScopes);
        expect(gmail.lastAuthAt, fixedNow);
        expect(gmail.disconnectedAt, isNull);
        expect(rawExisting!.status, ConnectorAccountStatuses.connected);
        expect(rawExisting.lastErrorType, isNull);
        expect(rawExisting.disconnectedAt, isNull);
        expect(await db.select(db.connectorAccounts).get(), hasLength(4));
      },
    );

    test(
      'reconnect preserves write scopes granted to the same account',
      () async {
        const gmailWriteScopes = [
          google_gmail.GmailApi.gmailComposeScope,
          google_gmail.GmailApi.gmailSendScope,
        ];
        for (final provider in googleConnectorAccountProviderTypes) {
          await metadataRepository.upsertAccount(
            provider: provider.storageValue,
            providerAccountIdHash: expectedAccountHash,
            displayEmail: 'person@example.test',
            status: ConnectorAccountStatuses.connected,
            grantedScopes: const [...expectedScopes, ...gmailWriteScopes],
            lastAuthAt: DateTime.utc(2026, 6, 19),
          );
        }
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer reconnect-token',
        });

        final target = (await service.listAccounts()).first;
        final plan = await service.consentPlan(targetAccount: target);
        expect(plan.retainedWrites, isEmpty);
        expect(plan.requestedScopes, expectedScopes);
        final summaries = await service.reconnect(plan);

        for (final summary in summaries) {
          expect(
            summary.grantedScopes.toSet(),
            {...expectedScopes, ...gmailWriteScopes},
            reason: 'reconnect must not drop previously granted write scopes',
          );
        }
      },
    );

    test(
      'native reconnect preserves a same-account grant added during consent',
      () async {
        const draftScope = google_gmail.GmailApi.gmailComposeScope;
        const sendScope = google_gmail.GmailApi.gmailSendScope;
        final targetRow = await metadataRepository.upsertAccount(
          provider: ConnectorProviderType.googleDrive.storageValue,
          providerAccountIdHash: expectedAccountHash,
          grantedScopes: expectedScopes,
        );
        await metadataRepository.upsertAccount(
          provider: ConnectorProviderType.googleCalendar.storageValue,
          providerAccountIdHash: expectedAccountHash,
          grantedScopes: const [sendScope],
          disconnectedAt: fixedNow,
        );
        final other = await metadataRepository.upsertAccount(
          provider: ConnectorProviderType.gmail.storageValue,
          providerAccountIdHash: _hashGoogleAccountId('other-google-user'),
          grantedScopes: const [sendScope],
        );
        final target = (await service.listAccounts()).singleWhere(
          (account) => account.id == targetRow.id,
        );
        final plan = await service.consentPlan(targetAccount: target);
        signInAdapter.beforeHeaders = () async {
          await metadataRepository.upsertAccount(
            provider: ConnectorProviderType.gmail.storageValue,
            providerAccountIdHash: expectedAccountHash,
            status: ConnectorAccountStatuses.authRequired,
            grantedScopes: const [draftScope],
          );
        };
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer synthetic-read',
        });

        final renewed = await service.reconnect(plan);

        expect(
          signInAdapter.authorizationRequests.single.scopes,
          expectedScopes,
        );
        expect(renewed, hasLength(4));
        for (final account in renewed) {
          expect(account.grantedScopes.toSet(), {
            ...expectedScopes,
            draftScope,
          });
        }
        expect(await metadataRepository.getAccount(other.id), other);
      },
    );

    test('a fresh Connect cannot replace an existing account', () async {
      await metadataRepository.upsertAccount(
        provider: ConnectorProviderType.gmail.storageValue,
        providerAccountIdHash: _hashGoogleAccountId('other-google-user'),
        displayEmail: 'other@example.test',
        status: ConnectorAccountStatuses.connected,
        grantedScopes: const [
          ...expectedScopes,
          google_gmail.GmailApi.gmailSendScope,
        ],
        lastAuthAt: DateTime.utc(2026, 6, 19),
      );

      await expectLater(
        service.connect(),
        throwsA(
          isA<GoogleConnectorConsentException>().having(
            (error) => error.failure,
            'failure',
            GoogleConnectorConsentFailure.stalePlan,
          ),
        ),
      );
      expect(signInAdapter.authenticateCalls, 0);
      expect(await service.listAccounts(), hasLength(1));
    });

    test('grantWriteAccess requests read plus family write operations and '
        'persists the union across provider rows', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer read-token'});
      final target = (await service.connect()).first;
      signInAdapter.headerQueue.add({'Authorization': 'Bearer write-token'});

      final summaries = await service.grantWriteAccess(
        product: GoogleConnectorProduct.gmail,
        plan: await service.consentPlan(
          targetAccount: target,
          writeProduct: GoogleConnectorProduct.gmail,
        ),
      );

      const gmailWriteScopes = [
        google_gmail.GmailApi.gmailComposeScope,
        google_gmail.GmailApi.gmailSendScope,
      ];
      expect(signInAdapter.authorizationRequests.last.scopes, [
        ...expectedScopes,
        ...gmailWriteScopes,
      ]);
      for (final summary in summaries) {
        expect(summary.grantedScopes.toSet(), {
          ...expectedScopes,
          ...gmailWriteScopes,
        });
      }
      final rawRows = await db.select(db.connectorAccounts).get();
      for (final row in rawRows) {
        expect((jsonDecode(row.grantedScopesJson) as List).toSet(), {
          ...expectedScopes,
          ...gmailWriteScopes,
        });
      }
    });

    test(
      'grantWriteAccess preserves other families\' earlier write grants',
      () async {
        signInAdapter.headerQueue.add({'Authorization': 'Bearer t1'});
        final initial = (await service.connect()).first;
        signInAdapter.headerQueue.add({'Authorization': 'Bearer drive-write'});
        final updated = await service.grantWriteAccess(
          product: GoogleConnectorProduct.drive,
          plan: await service.consentPlan(
            targetAccount: initial,
            writeProduct: GoogleConnectorProduct.drive,
          ),
        );
        signInAdapter.headerQueue.add({'Authorization': 'Bearer t2'});

        final summaries = await service.grantWriteAccess(
          product: GoogleConnectorProduct.calendar,
          plan: await service.consentPlan(
            targetAccount: updated.first,
            writeProduct: GoogleConnectorProduct.calendar,
          ),
        );

        for (final summary in summaries) {
          expect(summary.grantedScopes.toSet(), {
            ...expectedScopes,
            google_drive.DriveApi.driveFileScope,
            google_calendar.CalendarApi.calendarEventsScope,
          });
        }
      },
    );

    test('grantWriteAccess rejects products without write operations', () {
      expect(
        () =>
            service.grantWriteAccess(product: GoogleConnectorProduct.contacts),
        throwsArgumentError,
      );
      expect(signInAdapter.authorizationRequests, isEmpty);
    });

    test('full registry scope union stays within the metadata byte '
        'guard', () async {
      final allScopes = requiredGoogleConnectorScopesForOperations(
        GoogleConnectorOperation.values,
      );
      final row = await metadataRepository.upsertAccount(
        provider: ConnectorProviderType.gmail.storageValue,
        providerAccountIdHash: expectedAccountHash,
        status: ConnectorAccountStatuses.connected,
        grantedScopes: allScopes,
      );
      expect(jsonDecode(row.grantedScopesJson), allScopes);
    });

    test(
      'a different account cannot supply a missing Calendar permission',
      () async {
        const read = GoogleConnectorOperation.calendarEventsRead;
        const discovery = GoogleConnectorOperation.calendarListRead;
        final a = await metadataRepository.upsertAccount(
          provider: ConnectorProviderType.googleCalendar.storageValue,
          providerAccountIdHash: expectedAccountHash,
          displayEmail: 'person@example.test',
          grantedScopes: read.requiredScopes,
        );
        final b = await metadataRepository.upsertAccount(
          provider: ConnectorProviderType.googleCalendar.storageValue,
          providerAccountIdHash: _hashGoogleAccountId('different-google-user'),
          displayEmail: 'other@example.test',
          grantedScopes: [...read.requiredScopes, ...discovery.requiredScopes],
        );
        final accounts = await service.listAccounts();
        final plan = await service.consentPlan(
          targetAccount: accounts.singleWhere((account) => account.id == a.id),
        );
        expect(plan.targetAccountId, a.id);
        expect(plan.newlyRequested, contains(discovery));
        expect(plan.alreadyAllowed, [read]);

        final otherPlan = await service.consentPlan(
          targetAccount: accounts.singleWhere((account) => account.id == b.id),
        );
        await expectLater(
          service.reconnect(otherPlan),
          throwsA(
            isA<GoogleConnectorConsentException>().having(
              (error) => error.failure,
              'failure',
              GoogleConnectorConsentFailure.accountMismatch,
            ),
          ),
        );
        expect(signInAdapter.authorizationRequests, isEmpty);
        expect(
          (await metadataRepository.getAccount(a.id))!.grantedScopesJson,
          a.grantedScopesJson,
        );
        expect(
          (await metadataRepository.getAccount(b.id))!.grantedScopesJson,
          b.grantedScopesJson,
        );
      },
    );

    test('listAccounts returns active Google connector summaries', () async {
      await metadataRepository.upsertAccount(
        provider: ConnectorProviderType.googleDrive.storageValue,
        providerAccountIdHash: 'drive_hash',
        grantedScopes: expectedScopes,
      );
      await metadataRepository.upsertAccount(
        provider: ConnectorProviderType.gmail.storageValue,
        providerAccountIdHash: 'gmail_hash',
        status: ConnectorAccountStatuses.authRequired,
        grantedScopes: expectedScopes,
      );
      await metadataRepository.upsertAccount(
        provider: 'calendar',
        providerAccountIdHash: 'calendar_hash',
        grantedScopes: expectedScopes,
      );
      await metadataRepository.upsertAccount(
        provider: ConnectorProviderType.googleDrive.storageValue,
        providerAccountIdHash: 'disconnected_drive_hash',
        disconnectedAt: DateTime(2026, 6, 23),
      );

      final accounts = await service.listAccounts();

      expect(accounts.map((account) => account.provider), const [
        ConnectorProviderType.googleDrive,
        ConnectorProviderType.gmail,
        ConnectorProviderType.googleCalendar,
      ]);
      expect(accounts.map((account) => account.status), const [
        ConnectorAccountStatus.connected,
        ConnectorAccountStatus.authRequired,
        ConnectorAccountStatus.connected,
      ]);
      expect(
        accounts.map((account) => account.grantedScopes),
        everyElement(expectedScopes),
      );
      expect(accounts.every((account) => account.disconnectedAt == null), true);
    });

    test('disconnect uses repository cleanup after platform failure', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer connect-token'});
      final accounts = await service.connect();
      final gmail = accounts.singleWhere(
        (account) => account.provider == ConnectorProviderType.gmail,
      );
      final drive = accounts.singleWhere(
        (account) => account.provider == ConnectorProviderType.googleDrive,
      );
      await metadataRepository.upsertItem(
        accountId: gmail.id,
        provider: ConnectorProviderType.gmail.storageValue,
        itemType: ConnectorItemKind.message.storageValue,
        providerItemIdHash: 'gmail_item_hash',
      );
      await metadataRepository.upsertItem(
        accountId: gmail.id,
        provider: ConnectorProviderType.gmail.storageValue,
        itemType: ConnectorItemKind.thread.storageValue,
        providerItemIdHash: 'gmail_thread_hash',
      );
      await metadataRepository.upsertItem(
        accountId: drive.id,
        provider: ConnectorProviderType.googleDrive.storageValue,
        itemType: ConnectorItemKind.file.storageValue,
        providerItemIdHash: 'drive_item_hash',
      );
      await connectorRepository.upsertCursor(
        accountId: gmail.id,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.message,
        cursorKind: 'history',
        cursorToken: 'gmail-cursor-token',
      );
      await connectorRepository.upsertCursor(
        accountId: gmail.id,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.thread,
        cursorKind: 'metadata',
        cursorToken: 'gmail-thread-cursor-token',
      );
      await connectorRepository.upsertCursor(
        accountId: drive.id,
        provider: ConnectorProviderType.googleDrive,
        kind: ConnectorItemKind.file,
        cursorKind: 'changes',
        cursorToken: 'drive-cursor-token',
      );
      await secureAccountStore.save(
        ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.gmail,
          accountUuid: gmail.accountUuid,
          kind: ConnectorSecretKind.session,
        ),
        'gmail-session-placeholder',
      );
      await secureAccountStore.save(
        ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.googleDrive,
          accountUuid: drive.accountUuid,
          kind: ConnectorSecretKind.session,
        ),
        'drive-session-placeholder',
      );
      signInAdapter.disconnectException = StateError(
        'raw provider disconnect failure',
      );

      await service.disconnect();

      expect(signInAdapter.disconnectCalls, 1);
      expect(secureAccountStore.values, isEmpty);
      expect(
        secureAccountStore.deletedAccounts.map((account) => account.provider),
        containsAll([
          ConnectorProviderType.googleDrive,
          ConnectorProviderType.gmail,
          ConnectorProviderType.googleCalendar,
          ConnectorProviderType.googleContacts,
        ]),
      );
      expect(await db.select(db.connectorAccounts).get(), isEmpty);
      expect(await db.select(db.connectorItems).get(), isEmpty);
      expect(await db.select(db.connectorSyncCursors).get(), isEmpty);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('connect propagates typed cancellation without raw UI strings', () {
      signInAdapter.authenticateException = const GoogleAuthException(
        code: GoogleAuthErrorCode.canceled,
      );

      expectLater(
        service.connect(),
        throwsA(
          isA<GoogleConnectorAuthException>().having(
            (error) => error.type,
            'type',
            GoogleConnectorAuthErrorType.userCancelled,
          ),
        ),
      );
    });

    test('connect maps provider failures to typed auth exceptions', () {
      signInAdapter.authorizationException = StateError(
        'raw provider auth failure',
      );

      expectLater(
        service.connect(),
        throwsA(
          isA<GoogleConnectorAuthException>().having(
            (error) => error.type,
            'type',
            GoogleConnectorAuthErrorType.providerError,
          ),
        ),
      );
    });
  });
}

class _FakeGoogleSignInAdapter implements GoogleConnectorSignInAdapter {
  int initializeCalls = 0;
  int authenticateCalls = 0;
  int disconnectCalls = 0;
  bool supportsInteractiveAuth = true;
  Object? authenticateException;
  Object? authorizationException;
  Object? disconnectException;

  Future<void> Function()? beforeHeaders;
  final headerQueue = <Map<String, String>?>[];
  final authorizationRequests = <_AuthorizationRequest>[];
  final authenticateScopeHints = <List<String>>[];
  GoogleConnectorSignInIdentity? _identity;

  @override
  GoogleConnectorSignInIdentity? get currentIdentity => _identity;

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {
    initializeCalls++;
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
    final exception = authorizationException;
    if (exception != null) {
      throw exception;
    }
    await beforeHeaders?.call();
    if (headerQueue.isEmpty) return null;
    return headerQueue.removeAt(0);
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    final exception = disconnectException;
    if (exception != null) {
      throw exception;
    }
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
  var closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return http.StreamedResponse(const Stream.empty(), 200);
  }

  @override
  void close() {
    closed = true;
    super.close();
  }
}

String _hashGoogleAccountId(String value) {
  return sha256
      .convert(utf8.encode('google_connector_account_v1:$value'))
      .toString();
}
