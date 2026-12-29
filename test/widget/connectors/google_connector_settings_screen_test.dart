// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:googleapis/people/v1.dart' as google_people;
import 'package:http/http.dart' as http;
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_account_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_secure_account_store.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_consent_plan.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_secret_models.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/google_connector_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/fake_connector_secure_account_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  group('GoogleConnectorSettingsScreen', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late FakeConnectorSecureAccountStore secureAccountStore;
    late _FakeGoogleSignInAdapter signInAdapter;
    GoogleConnectorClientFactory? factory;
    // The consent queue and its Futures must belong to the widget test clock.
    GoogleConnectorClientFactory clientFactory() =>
        factory ??= GoogleConnectorClientFactory(
          signInAdapter: signInAdapter,
          httpClientFactory: () => _NoopHttpClient(),
        );
    late List<Override> overrides;

    setUp(() async {
      await initTestPreferences();
      final ambientLoops = AppMotionFx.debugAmbientLoopsEnabled;
      AppMotionFx.debugAmbientLoopsEnabled = false;
      addTearDown(() => AppMotionFx.debugAmbientLoopsEnabled = ambientLoops);
      final result = createTestOverrides();
      db = result.db;
      metadataRepository = ConnectorMetadataRepository(db);
      secureAccountStore = FakeConnectorSecureAccountStore();
      signInAdapter = _FakeGoogleSignInAdapter();
      factory = null;
      overrides = [
        ...result.overrides,
        ...streamOverrides(),
        connectorSecureAccountStoreProvider.overrideWithValue(
          secureAccountStore,
        ),
        googleConnectorClientFactoryProvider.overrideWith(
          (_) => clientFactory(),
        ),
      ];
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> pumpSubject(
      WidgetTester tester, {
      GoogleConnectorSettingsSnapshot? snapshot,
      GoogleConnectorAccountService? accountService,
    }) async {
      // The screen gained a per-product "Agent access" section; a taller
      // surface keeps the actions and info blocks inside the lazy ListView
      // viewport so the assertions below can see them.
      tester.view.physicalSize = const Size(800, 1700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            if (accountService != null)
              googleConnectorAccountServiceProvider.overrideWithValue(
                accountService,
              ),
            if (snapshot != null)
              googleConnectorSettingsSnapshotProvider.overrideWith(
                (_) => Stream.value(snapshot),
              ),
          ],
          child: const GoogleConnectorSettingsScreen(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('shows disconnected state and privacy copy', (tester) async {
      await pumpSubject(
        tester,
        snapshot: GoogleConnectorSettingsSnapshot.empty,
      );

      expect(find.text('Google connectors'), findsOneWidget);
      expect(find.text('Not Connected'), findsOneWidget);
      expect(find.text('Connect'), findsOneWidget);
      expect(
        find.textContaining('caches only local connector metadata'),
        findsOneWidget,
      );
    });

    testWidgets('shows connected account, families, and last refresh', (
      tester,
    ) async {
      await pumpSubject(
        tester,
        snapshot: _snapshot(
          accounts: [
            _summary(
              provider: ConnectorProviderType.googleDrive,
              displayEmail: 'person@example.test',
              scopes: _settingsScopes,
            ),
            _summary(
              id: 2,
              provider: ConnectorProviderType.gmail,
              displayEmail: 'person@example.test',
              scopes: _settingsScopes,
            ),
          ],
          grantedProducts: GoogleConnectorProduct.values.toSet(),
          lastRefreshAt: DateTime(2026, 6, 24, 9, 15),
        ),
      );

      expect(find.text('Connected'), findsOneWidget);
      expect(find.text('Connected as person@example.test'), findsOneWidget);
      expect(find.textContaining('Google Drive'), findsWidgets);
      expect(find.text('Last refresh: 2026-06-24 09:15'), findsOneWidget);
      expect(find.text('Disconnect'), findsOneWidget);
    });

    testWidgets('maps auth-required state to reconnect without raw errors', (
      tester,
    ) async {
      await _seedAccount(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        status: ConnectorAccountStatuses.authRequired,
        lastErrorType: 'raw_provider_failure_sensitive_marker',
      );

      await pumpSubject(
        tester,
        snapshot: _snapshot(
          accounts: [
            _summary(
              provider: ConnectorProviderType.gmail,
              status: ConnectorAccountStatus.authRequired,
              lastErrorType: 'raw_provider_failure_sensitive_marker',
            ),
          ],
          status: GoogleConnectorSettingsStatus.reconnectRequired,
        ),
      );

      expect(find.text('Reconnect required'), findsOneWidget);
      expect(find.text('Reconnect'), findsOneWidget);
      expect(find.textContaining('sensitive_marker'), findsNothing);
      expect(find.textContaining('raw_provider_failure'), findsNothing);
    });

    testWidgets('scope dialog appears before OAuth starts', (tester) async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer fake-token'});
      await pumpSubject(
        tester,
        snapshot: GoogleConnectorSettingsSnapshot.empty,
      );

      await _openDialog(tester, find.text('Connect'));

      expect(find.text('Review Google access'), findsWidgets);
      expect(find.textContaining('Write or send access'), findsWidgets);
      expect(signInAdapter.authenticateCalls, 0);

      await tester.tap(_inDialog(find.text('Connect')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(signInAdapter.authenticateCalls, 1);
      expect(
        await db.select(db.connectorAccounts).get(),
        hasLength(googleConnectorAccountProviderTypes.length),
      );
    });

    testWidgets('shows per-family access chips with write opt-in rows', (
      tester,
    ) async {
      await pumpSubject(
        tester,
        snapshot: _snapshot(
          accounts: [
            _summary(
              provider: ConnectorProviderType.gmail,
              displayEmail: 'person@example.test',
              scopes: const [
                ..._settingsScopes,
                google_gmail.GmailApi.gmailComposeScope,
                google_gmail.GmailApi.gmailSendScope,
              ],
            ),
          ],
          grantedProducts: GoogleConnectorProduct.values.toSet(),
        ),
      );

      // SectionHeader uppercases its label.
      expect(find.text('AGENT ACCESS'), findsOneWidget);
      // Gmail has its write scopes; drive and calendar are read-only with an
      // opt-in; contacts is read-only with no write support.
      expect(find.text('Read & write'), findsOneWidget);
      expect(find.text('Read-only'), findsNWidgets(3));
      expect(find.text('Enable write & send'), findsNWidgets(2));
    });

    for (final desktop in [false, true]) {
      testWidgets(
        'fresh Connect shows the complete flat read list (desktop=$desktop)',
        (tester) async {
          final service = _RecordingConsentService(desktop: desktop);
          await pumpSubject(
            tester,
            snapshot: GoogleConnectorSettingsSnapshot.empty,
            accountService: service,
          );

          await _openDialog(tester, find.text('Connect'));

          final dialog = _dialogTexts(tester);
          expect(_permissionBodies(dialog), _readBodies());
          expect(
            dialog.where((text) => text == 'Allow Google Calendar read access'),
            hasLength(1),
          );
          for (final absent in [
            _l10n.googleConnectorConsentNewSection,
            _l10n.googleConnectorConsentAlreadyAllowedSection,
            _l10n.googleConnectorConsentAccountNoteUnnamed,
          ]) {
            expect(dialog, isNot(contains(absent)));
          }
          expect(service.targetAccount, isNull);
          expect(service.submittedPlan, isNull);
          await tester.tap(_inDialog(find.text('Connect')));
          await tester.pumpAndSettle();
          expect(service.action, 'connect');
          expect(service.submittedPlan, same(service.preparedPlan));
          expect(service.preparations, 1);
        },
      );
    }

    testWidgets(
      'native Reconnect lists only discovery as new on a legacy account',
      (tester) async {
        final account = _summary(
          provider: ConnectorProviderType.googleDrive,
          displayEmail: 'person@example.test',
          scopes: const [
            ..._legacySettingsScopes,
            google_calendar.CalendarApi.calendarEventsScope,
          ],
        );
        final service = _RecordingConsentService(desktop: false);
        await pumpSubject(
          tester,
          snapshot: _fromAccount(account),
          accountService: service,
        );
        await _openDialog(tester, find.text('Reconnect'));

        final dialog = _dialogTexts(tester);
        final newHeading = dialog.indexOf(
          _l10n.googleConnectorConsentNewSection,
        );
        final allowedHeading = dialog.indexOf(
          _l10n.googleConnectorConsentAlreadyAllowedSection,
        );
        expect(newHeading, greaterThan(0));
        expect(allowedHeading, greaterThan(newHeading));
        expect(
          dialog.take(newHeading),
          contains(
            _l10n.googleConnectorConsentAccountNote('person@example.test'),
          ),
        );
        expect(_permissionBodies(dialog.sublist(newHeading, allowedHeading)), [
          _calendarListBody,
        ]);
        expect(
          _permissionBodies(dialog.sublist(allowedHeading)),
          _readBodies(includeCalendarList: false),
        );
        expect(
          dialog,
          isNot(contains(_l10n.googleConnectorConsentRenewWritesNote)),
        );
        expect(service.targetAccount, same(account));

        final headings = tester.widgetList<Semantics>(
          _inDialog(
            find.byWidgetPredicate(
              (widget) =>
                  widget is Semantics && widget.properties.header == true,
            ),
          ),
        );
        expect(headings.map((heading) => (heading.child! as Text).data), [
          _l10n.googleConnectorConsentNewSection,
          _l10n.googleConnectorConsentAlreadyAllowedSection,
        ]);
      },
    );

    testWidgets(
      'desktop Reconnect discloses and submits exactly the retained writes',
      (tester) async {
        final account = _summary(
          provider: ConnectorProviderType.googleDrive,
          scopes: const [
            ..._legacySettingsScopes,
            google_gmail.GmailApi.gmailComposeScope,
            google_calendar.CalendarApi.calendarEventsScope,
          ],
        );
        final service = _RecordingConsentService(desktop: true);
        final otherAccount = _summary(
          id: 2,
          provider: ConnectorProviderType.gmail,
          displayEmail: 'other@example.test',
          scopes: const [
            ..._settingsScopes,
            google_gmail.GmailApi.gmailSendScope,
          ],
          updatedAt: account.updatedAt.subtract(const Duration(days: 1)),
        );
        await pumpSubject(
          tester,
          snapshot: GoogleConnectorSettingsSnapshot.fromAccounts(
            accounts: [otherAccount, account],
            cursors: [],
          ),
          accountService: service,
        );
        await _openDialog(tester, find.text('Reconnect'));

        final dialog = _dialogTexts(tester);
        expect(
          dialog,
          contains(_l10n.googleConnectorConsentAccountNoteUnnamed),
        );
        final newHeading = dialog.indexOf(
          _l10n.googleConnectorConsentNewSection,
        );
        final allowedHeading = dialog.indexOf(
          _l10n.googleConnectorConsentAlreadyAllowedSection,
        );
        expect(newHeading, greaterThan(0));
        expect(allowedHeading, greaterThan(newHeading));
        expect(_permissionBodies(dialog.sublist(newHeading, allowedHeading)), [
          _calendarListBody,
        ]);
        expect(
          dialog[allowedHeading + 1],
          _l10n.googleConnectorConsentRenewWritesNote,
        );
        expect(_permissionBodies(dialog.sublist(allowedHeading)), [
          ..._readBodies(includeCalendarList: false),
          _l10n.googleConnectorConsentWriteBody(
            _l10n.googleConnectorOperationGmailDraftCreate,
          ),
          _calendarWriteBody,
        ]);
        expect(service.targetAccount, same(account));
        expect(service.submittedPlan, isNull);
        await tester.tap(_inDialog(find.text('Reconnect')));
        await tester.pumpAndSettle();

        expect(service.action, 'reconnect');
        expect(service.submittedPlan, same(service.preparedPlan));
        expect(service.preparations, 1);
        expect(service.submittedPlan!.requestedScopes, [
          ..._settingsScopes,
          google_gmail.GmailApi.gmailComposeScope,
          google_calendar.CalendarApi.calendarEventsScope,
        ]);
      },
    );

    for (final retainCalendar in [false, true]) {
      testWidgets(
        'desktop Drive write displays only its request and retained writes '
        '(retain Calendar=$retainCalendar)',
        (tester) async {
          final account = _summary(
            provider: ConnectorProviderType.googleDrive,
            displayEmail: 'person@example.test',
            scopes: [
              ..._settingsScopes,
              if (retainCalendar)
                google_calendar.CalendarApi.calendarEventsScope,
            ],
          );
          final service = _RecordingConsentService(desktop: true);
          await pumpSubject(
            tester,
            snapshot: _fromAccount(account),
            accountService: service,
          );
          await _openDialog(
            tester,
            find.widgetWithText(SettingsRow, 'Google Drive'),
          );

          final dialog = _dialogTexts(tester);
          expect(
            dialog,
            isNot(contains(_l10n.googleConnectorConsentNewSection)),
          );
          expect(
            dialog,
            contains(
              _l10n.googleConnectorConsentAccountNote('person@example.test'),
            ),
          );
          final alreadyAllowed = _inDialog(
            find.text(_l10n.googleConnectorConsentAlreadyAllowedSection),
          );
          final note = _inDialog(
            find.text(_l10n.googleConnectorConsentRenewWritesNote),
          );
          expect(
            alreadyAllowed,
            retainCalendar ? findsOneWidget : findsNothing,
          );
          expect(note, retainCalendar ? findsOneWidget : findsNothing);
          expect(_permissionBodies(dialog), [
            _l10n.googleConnectorConsentWriteBody(
              _l10n.googleConnectorOperationDriveFileWrite,
            ),
            if (retainCalendar) _calendarWriteBody,
          ]);
          if (retainCalendar) {
            expect(
              dialog.indexOf(_calendarWriteBody),
              greaterThan(
                dialog.indexOf(_l10n.googleConnectorConsentRenewWritesNote),
              ),
            );
          }

          await tester.tap(_inDialog(find.text('Enable write & send')));
          await tester.pumpAndSettle();
          expect(service.targetAccount, same(account));
          expect(service.submittedProduct, GoogleConnectorProduct.drive);
          expect(service.submittedPlan, same(service.preparedPlan));
          expect(service.preparations, 1);
          expect(service.submittedPlan!.requestedScopes, [
            ..._settingsScopes,
            google_drive.DriveApi.driveFileScope,
            if (retainCalendar) google_calendar.CalendarApi.calendarEventsScope,
          ]);
        },
      );
    }

    for (final hasWrite in [false, true]) {
      testWidgets('legacy Calendar displays known event access (write=$hasWrite)', (
        tester,
      ) async {
        final account = _summary(
          provider: ConnectorProviderType.googleDrive,
          scopes: [
            ..._legacySettingsScopes,
            if (hasWrite) google_calendar.CalendarApi.calendarEventsScope,
          ],
        );
        final service = _RecordingConsentService(desktop: true);
        await pumpSubject(
          tester,
          snapshot: _fromAccount(account),
          accountService: service,
        );
        final calendar = find.widgetWithText(SettingsRow, 'Google Calendar');
        final row = tester.widget<SettingsRow>(calendar);
        const description = 'Google Calendar: Known events only';
        final label = hasWrite
            ? '$description. ${_l10n.googleConnectorCalendarListMissingSubtitle}'
            : '${_l10n.googleConnectorEnableWriteSemantic('Google Calendar')}. $description';
        expect(row.rightText, _l10n.googleConnectorAccessKnownEventsOnly);
        expect(
          row.subtitle,
          hasWrite
              ? _l10n.googleConnectorCalendarListMissingSubtitle
              : _l10n.googleConnectorEnableWriteAction,
        );
        expect(row.showChevron, !hasWrite);
        expect(
          find.bySemanticsLabel(RegExp(RegExp.escape(label))),
          findsOneWidget,
        );
        if (hasWrite) {
          expect(row.onTap, isNull);
          await tester.tap(calendar);
          await tester.pumpAndSettle();
          expect(find.byType(AppDialog), findsNothing);
          expect(service.preparedPlan, isNull);
        } else {
          await _openDialog(tester, calendar);
          expect(_permissionBodies(_dialogTexts(tester)), [
            _calendarWriteBody,
            _calendarListBody,
          ]);
          expect(
            _inDialog(
              find.text(_l10n.googleConnectorConsentAlreadyAllowedSection),
            ),
            findsNothing,
          );
        }
      });
    }

    testWidgets('cancelling the confirmation never submits its plan', (
      tester,
    ) async {
      final account = _summary(
        provider: ConnectorProviderType.googleDrive,
        scopes: _settingsScopes,
      );
      final service = _RecordingConsentService(desktop: true);
      await pumpSubject(
        tester,
        snapshot: _fromAccount(account),
        accountService: service,
      );
      await _openDialog(tester, find.text('Reconnect'));
      await tester.tap(_inDialog(find.text('Cancel')));
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsNothing);
      expect(service.preparedPlan, isNotNull);
      expect(service.submittedPlan, isNull);
    });

    for (final (error, message, warning) in [
      (
        const GoogleConnectorConsentException.accountMismatch(),
        _l10n.googleConnectorAuthAccountMismatch,
        true,
      ),
      (
        const GoogleConnectorConsentException.partialGrant(
          requiredScopes: [
            ..._settingsScopes,
            google_calendar.CalendarApi.calendarEventsScope,
          ],
          missingScopes: [google_calendar.CalendarApi.calendarEventsScope],
        ),
        _l10n.googleConnectorAuthPartialGrant,
        true,
      ),
      (
        const GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.userCancelled,
        ),
        _l10n.googleConnectorAuthCancelled,
        false,
      ),
    ]) {
      testWidgets(
        'failed consent reports "$message" with the previous access visible',
        (tester) async {
          final account = _summary(
            provider: ConnectorProviderType.googleDrive,
            displayEmail: 'person@example.test',
            scopes: const [
              ..._settingsScopes,
              google_calendar.CalendarApi.calendarEventsScope,
            ],
          );
          final service = _RecordingConsentService(
            desktop: true,
            submissionError: error,
          );
          await pumpSubject(
            tester,
            snapshot: _fromAccount(account),
            accountService: service,
          );
          await _openDialog(tester, find.text('Reconnect'));
          await tester.tap(_inDialog(find.text('Reconnect')));
          await tester.pumpAndSettle();
          expect(service.submittedPlan, same(service.preparedPlan));
          expect(service.preparations, 1);
          final toast = find.byType(SnackBar);
          expect(
            find.descendant(of: toast, matching: find.text(message)),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: toast,
              matching: find.byIcon(AppIcons.warningAmberOutlined),
            ),
            warning ? findsOneWidget : findsNothing,
          );
          expect(find.text('Connected as person@example.test'), findsOneWidget);
          final calendar = tester.widget<SettingsRow>(
            find.widgetWithText(SettingsRow, 'Google Calendar'),
          );
          expect(calendar.rightText, _l10n.googleConnectorAccessReadWrite);
        },
      );
    }

    testWidgets('Reconnect disclosures scroll at 200 percent text scale', (
      tester,
    ) async {
      final account = _summary(
        provider: ConnectorProviderType.googleDrive,
        displayEmail: 'person.with.a.long.name@example.test',
        scopes: const [
          ..._legacySettingsScopes,
          google_calendar.CalendarApi.calendarEventsScope,
        ],
      );
      final service = _RecordingConsentService(desktop: true);
      await pumpSubject(
        tester,
        snapshot: _fromAccount(account),
        accountService: service,
      );
      await _openDialog(tester, find.text('Reconnect'));

      tester.view.physicalSize = const Size(412, 700);
      tester.binding.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(
        tester.binding.platformDispatcher.clearTextScaleFactorTestValue,
      );
      await tester.pumpAndSettle();
      final body = _inDialog(find.text(_calendarWriteBody));
      final scroll = _inDialog(find.byType(Scrollable));
      expect(tester.widget<Text>(body).maxLines, isNull);
      expect(tester.widget<Text>(body).overflow, isNull);
      expect(scroll, findsOneWidget);
      final scrollState = tester.state<ScrollableState>(scroll);
      expect(scrollState.position.maxScrollExtent, greaterThan(0));
      await tester.ensureVisible(body);
      await tester.pumpAndSettle();
      expect(body.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      final cancel = _inDialog(find.text('Cancel'));
      final reconnect = _inDialog(find.text('Reconnect'));
      expect(cancel.hitTestable(), findsOneWidget);
      expect(reconnect.hitTestable(), findsOneWidget);
      final buttons = tester.widgetList<AppDialogButton>(
        _inDialog(find.byType(AppDialogButton)),
      );
      expect(buttons.map((button) => button.label), ['Cancel', 'Reconnect']);
      expect(buttons.any((button) => button.autofocus), isFalse);
    });

    testWidgets('write opt-in shows write consent copy before OAuth and '
        'persists write scopes', (tester) async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer write-token'});
      await _seedAccount(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        providerAccountIdHash:
            _FakeGoogleSignInAdapter.identity.providerAccountIdHash,
        scopes: _settingsScopes,
      );
      final service = GoogleConnectorAccountService(
        clientFactory: clientFactory(),
        metadataRepository: metadataRepository,
        connectorRepository: ConnectorRepositoryImpl(
          db,
          metadata: metadataRepository,
          secureAccountStore: secureAccountStore,
        ),
      );
      final account = (await service.listAccounts()).single;
      await pumpSubject(tester, snapshot: _fromAccount(account));

      final gmailRow = find.widgetWithText(SettingsRow, 'Gmail');
      await _openDialog(tester, gmailRow);

      expect(find.text('Allow Gmail write or send access'), findsOneWidget);
      expect(
        find.textContaining('create Gmail drafts for this action'),
        findsOneWidget,
      );
      expect(
        find.textContaining('send Gmail messages for this action'),
        findsOneWidget,
      );
      expect(signInAdapter.authenticateCalls, 0);

      await tester.tap(_inDialog(find.text('Enable write & send')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(signInAdapter.authenticateCalls, 1);
      final rows = await db.select(db.connectorAccounts).get();
      expect(rows, hasLength(googleConnectorAccountProviderTypes.length));
      for (final row in rows) {
        expect(
          row.grantedScopesJson,
          contains(google_gmail.GmailApi.gmailSendScope),
        );
        expect(
          row.grantedScopesJson,
          contains(google_gmail.GmailApi.gmailComposeScope),
        );
      }
    });

    testWidgets('disconnect confirmation removes local connector cache', (
      tester,
    ) async {
      final drive = await _seedAccount(
        metadataRepository,
        provider: ConnectorProviderType.googleDrive,
        displayEmail: 'person@example.test',
        scopes: _settingsScopes,
      );
      final gmail = await _seedAccount(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        displayEmail: 'person@example.test',
        scopes: _settingsScopes,
      );
      await metadataRepository.upsertItem(
        accountId: drive.id,
        provider: ConnectorProviderType.googleDrive.storageValue,
        itemType: ConnectorItemKind.file.storageValue,
        providerItemIdHash: 'drive_item_hash',
      );
      await metadataRepository.upsertCursor(
        accountId: gmail.id,
        provider: ConnectorProviderType.gmail.storageValue,
        itemType: ConnectorItemKind.message.storageValue,
        cursorKind: 'history',
      );
      await secureAccountStore.save(
        ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.googleDrive,
          accountUuid: drive.accountUuid,
          kind: ConnectorSecretKind.session,
        ),
        'drive-session',
      );
      await secureAccountStore.save(
        ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.gmail,
          accountUuid: gmail.accountUuid,
          kind: ConnectorSecretKind.session,
        ),
        'gmail-session',
      );

      await pumpSubject(
        tester,
        snapshot: _snapshot(
          accounts: [
            _summary(
              id: drive.id,
              accountUuid: drive.accountUuid,
              provider: ConnectorProviderType.googleDrive,
              displayEmail: 'person@example.test',
              scopes: _settingsScopes,
            ),
            _summary(
              id: gmail.id,
              accountUuid: gmail.accountUuid,
              provider: ConnectorProviderType.gmail,
              displayEmail: 'person@example.test',
              scopes: _settingsScopes,
            ),
          ],
          grantedProducts: GoogleConnectorProduct.values.toSet(),
        ),
      );
      await tester.tap(find.text('Disconnect'));
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('Disconnect Google connectors?'), findsOneWidget);

      await tester.tap(find.text('Disconnect').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(signInAdapter.disconnectCalls, 1);
      expect(await db.select(db.connectorAccounts).get(), isEmpty);
      expect(await db.select(db.connectorItems).get(), isEmpty);
      expect(await db.select(db.connectorSyncCursors).get(), isEmpty);
      expect(secureAccountStore.values, isEmpty);
    });
  });
}

const _commonReadScopes = [
  google_drive.DriveApi.driveMetadataReadonlyScope,
  google_drive.DriveApi.driveReadonlyScope,
  google_gmail.GmailApi.gmailMetadataScope,
  google_gmail.GmailApi.gmailReadonlyScope,
  google_calendar.CalendarApi.calendarEventsReadonlyScope,
];
const _legacySettingsScopes = [
  ..._commonReadScopes,
  google_people.PeopleServiceApi.contactsReadonlyScope,
];
const _settingsScopes = [
  ..._commonReadScopes,
  google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
  google_people.PeopleServiceApi.contactsReadonlyScope,
];

Future<ConnectorAccount> _seedAccount(
  ConnectorMetadataRepository repository, {
  required ConnectorProviderType provider,
  String? providerAccountIdHash,
  String displayEmail = 'person@example.test',
  String? displayName,
  String status = ConnectorAccountStatuses.connected,
  List<String> scopes = const [],
  String? lastErrorType,
}) {
  return repository.upsertAccount(
    provider: provider.storageValue,
    providerAccountIdHash:
        providerAccountIdHash ?? '${provider.storageValue}_account_hash',
    displayEmail: displayEmail,
    displayName: displayName,
    status: status,
    grantedScopes: scopes,
    lastErrorType: lastErrorType,
    lastAuthAt: DateTime(2026, 6, 24, 8),
  );
}

GoogleConnectorSettingsSnapshot _snapshot({
  required List<ConnectorAccountSummary> accounts,
  GoogleConnectorSettingsStatus status =
      GoogleConnectorSettingsStatus.connected,
  Set<GoogleConnectorProduct> grantedProducts = const {},
  DateTime? lastRefreshAt,
}) {
  return GoogleConnectorSettingsSnapshot(
    accounts: accounts,
    status: status,
    grantedProducts: grantedProducts,
    productAccess: {
      for (final product in GoogleConnectorProduct.values)
        product: googleConnectorProductAccess(
          grantedScopes: accounts.firstOrNull?.grantedScopes ?? const [],
          product: product,
        ),
    },
    primaryAccount: accounts.isEmpty ? null : accounts.first,
    lastRefreshAt: lastRefreshAt,
  );
}

ConnectorAccountSummary _summary({
  int id = 1,
  String? accountUuid,
  required ConnectorProviderType provider,
  ConnectorAccountStatus status = ConnectorAccountStatus.connected,
  List<String> scopes = const [],
  String? displayEmail,
  String? displayName,
  String? lastErrorType,
  DateTime? updatedAt,
}) {
  final now = DateTime(2026, 6, 24, 8);
  return ConnectorAccountSummary(
    id: id,
    accountUuid: accountUuid ?? 'account-$id',
    provider: provider,
    status: status,
    grantedScopes: scopes,
    createdAt: now,
    updatedAt: updatedAt ?? now,
    displayEmail: displayEmail,
    displayName: displayName,
    lastErrorType: lastErrorType,
    lastAuthAt: now,
  );
}

final _l10n = AppLocalizationsEn();

String get _calendarListBody => _l10n.googleConnectorConsentReadBody(
  _l10n.googleConnectorOperationCalendarListRead,
);
String get _calendarWriteBody => _l10n.googleConnectorConsentWriteBody(
  _l10n.googleConnectorOperationCalendarEventsWrite,
);

List<String> _readBodies({bool includeCalendarList = true}) => [
  for (final operation in [
    _l10n.googleConnectorOperationDriveMetadataList,
    _l10n.googleConnectorOperationDriveContentRead,
    _l10n.googleConnectorOperationGmailMetadataList,
    _l10n.googleConnectorOperationGmailContentRead,
    _l10n.googleConnectorOperationCalendarEventsRead,
    if (includeCalendarList) _l10n.googleConnectorOperationCalendarListRead,
    _l10n.googleConnectorOperationContactsRead,
  ])
    _l10n.googleConnectorConsentReadBody(operation),
];

Iterable<String> _permissionBodies(Iterable<String> dialog) => dialog.where(
  (text) => text.startsWith('UnboundChat can use this permission'),
);

GoogleConnectorSettingsSnapshot _fromAccount(ConnectorAccountSummary account) =>
    GoogleConnectorSettingsSnapshot.fromAccounts(
      accounts: [account],
      cursors: [],
    );

Finder _inDialog(Finder finder) =>
    find.descendant(of: find.byType(AppDialog), matching: finder);

List<String> _dialogTexts(WidgetTester tester) => tester
    .widgetList<Text>(_inDialog(find.byType(Text)))
    .map((text) => text.data)
    .nonNulls
    .toList();

Future<void> _openDialog(WidgetTester tester, Finder entry) async {
  await tester.ensureVisible(entry);
  await tester.tap(entry);
  await tester.pumpAndSettle();
  expect(find.byType(AppDialog), findsOneWidget);
}

class _RecordingConsentService implements GoogleConnectorAccountService {
  _RecordingConsentService({required this.desktop, this.submissionError});

  final bool desktop;
  final Object? submissionError;
  ConnectorAccountSummary? targetAccount;
  GoogleConnectorConsentPlan? preparedPlan;
  GoogleConnectorConsentPlan? submittedPlan;
  GoogleConnectorProduct? submittedProduct;
  String? action;
  int preparations = 0;

  @override
  Future<GoogleConnectorConsentPlan> consentPlan({
    ConnectorAccountSummary? targetAccount,
    GoogleConnectorProduct? writeProduct,
  }) async {
    preparations++;
    this.targetAccount = targetAccount;
    return preparedPlan = GoogleConnectorConsentPlan(
      targetAccount: targetAccount,
      targetProviderAccountIdHash: targetAccount == null
          ? null
          : 'synthetic-hash',
      writeProduct: writeProduct,
      desktop: desktop,
    );
  }

  @override
  Future<List<ConnectorAccountSummary>> connect({
    GoogleConnectorConsentPlan? plan,
    GoogleConnectorAuthMode mode = GoogleConnectorAuthMode.interactive,
  }) => _submit('connect', plan);

  @override
  Future<List<ConnectorAccountSummary>> reconnect(
    GoogleConnectorConsentPlan plan,
  ) => _submit('reconnect', plan);

  @override
  Future<List<ConnectorAccountSummary>> grantWriteAccess({
    required GoogleConnectorProduct product,
    GoogleConnectorConsentPlan? plan,
    GoogleConnectorAuthMode mode = GoogleConnectorAuthMode.interactive,
  }) {
    submittedProduct = product;
    return _submit('write', plan);
  }

  Future<List<ConnectorAccountSummary>> _submit(
    String action,
    GoogleConnectorConsentPlan? plan,
  ) async {
    this.action = action;
    submittedPlan = plan;
    if (submissionError case final error?) throw error;
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGoogleSignInAdapter implements GoogleConnectorSignInAdapter {
  static const identity = GoogleConnectorSignInIdentity(
    id: 'google-user-1',
    email: 'person@example.test',
    displayName: 'Example Person',
  );

  int authenticateCalls = 0;
  int disconnectCalls = 0;
  final headerQueue = <Map<String, String>?>[];
  GoogleConnectorSignInIdentity? _identity;

  @override
  GoogleConnectorSignInIdentity? get currentIdentity => _identity;

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {}

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  }) async {
    authenticateCalls++;
    return _identity = identity;
  }

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
    String? expectedProviderAccountIdHash,
  }) async {
    if (headerQueue.isEmpty) return null;
    return headerQueue.removeAt(0);
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    _identity = null;
  }
}

class _NoopHttpClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return http.StreamedResponse(const Stream.empty(), 200);
  }
}
