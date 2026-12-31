// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/dialog_scroll.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  testWidgets('closing a Guest dialog twice keeps the last GoRouter page', (
    tester,
  ) async {
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => Consumer(
            builder: (context, ref, _) => Scaffold(
              body: TextButton(
                onPressed: () => unawaited(
                  showLegacyGuestWorkspaceDetails(
                    context: context,
                    ref: ref,
                    detection: const LegacyGuestWorkspaceDetection(
                      hasLegacyData: false,
                      rowCount: 0,
                      targetIsEmpty: true,
                      choice: null,
                    ),
                  ),
                ),
                child: const Text('Root page'),
              ),
            ),
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp.router(
          routerConfig: router,
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Root page'));
    await tester.pumpAndSettle();
    final queuedClose = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, 'Close'))
        .onPressed!;
    await tester.tap(find.text('Close'));
    queuedClose();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(router.routerDelegate.currentConfiguration.matches, hasLength(1));
    expect(find.text('Root page'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(router.routerDelegate.currentConfiguration.matches, hasLength(1));
  });

  for (final kind in _DialogKind.values) {
    if (kind != _DialogKind.information) {
      testWidgets('$kind keeps the decision reachable at double text size', (
        tester,
      ) async {
        await _openDialog(tester, kind);
        await expectDialogScroll(
          tester,
          keyboard: kind == _DialogKind.sync ? 180 : 0,
        );
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
      });
    }
    final labels = switch (kind) {
      _DialogKind.import => ['Import into this account', 'Keep separate'],
      _DialogKind.sync => ['Sync Now', 'Keep Local'],
      _DialogKind.information => ['Close'],
    };
    for (final label in labels) {
      testWidgets('$kind $label double tap closes only its dialog once', (
        tester,
      ) async {
        final host = await _openDialog(tester, kind);
        final button = find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate(
            (widget) => widget is ButtonStyleButton,
          ),
        );
        final staleTap = tester.widget<ButtonStyleButton>(button).onPressed!;
        await tester.tap(button);
        // A queued tap can still invoke the callback after hit testing stops.
        staleTap();
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(host.observer.popped, hasLength(1));
        expect(host.observer.popped.single, isA<PopupRoute<dynamic>>());
        expect(find.text('Dialog launcher'), findsOneWidget);
        expect(host.completions, 1);
        switch (kind) {
          case _DialogKind.import:
            expect(host.choices, [
              label == 'Keep separate' ? 'keep_guest_only' : 'import_requested',
            ]);
            expect(host.importCalls, label == 'Keep separate' ? 0 : 1);
          case _DialogKind.sync:
            expect(host.syncResult, label == 'Sync Now');
            expect(host.syncCalls, label == 'Sync Now' ? 1 : 0);
          case _DialogKind.information:
            break;
        }
        // A queued callback must also be harmless after the route is gone.
        staleTap();
        expect(tester.takeException(), isNull);
        expect(host.observer.popped, hasLength(1));
      });

      testWidgets('$kind $label ignores a tap while another route is on top', (
        tester,
      ) async {
        final host = await _openDialog(tester, kind);
        final button = find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate(
            (widget) => widget is ButtonStyleButton,
          ),
        );
        final staleTap = tester.widget<ButtonStyleButton>(button).onPressed!;
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        unawaited(
          navigator.push<bool>(
            MaterialPageRoute<bool>(
              builder: (_) => const Scaffold(body: Text('New top page')),
            ),
          ),
        );
        await tester.pumpAndSettle();

        staleTap();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('New top page'), findsOneWidget);
        expect(host.observer.popped, isEmpty);
        expect(host.completions, 0);
        expect(host.choices, isEmpty);
        expect(host.importCalls, 0);
        expect(host.syncCalls, 0);

        navigator.pop<bool>(false);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(host.completions, 1);
        expect(host.observer.popped, hasLength(2));
      });
    }

    testWidgets('$kind keeps Back dismissal without choosing an action', (
      tester,
    ) async {
      final host = await _openDialog(tester, kind);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(host.observer.popped, hasLength(1));
      expect(host.completions, 1);
      expect(host.choices, isEmpty);
      expect(host.importCalls, 0);
      expect(host.syncCalls, 0);
    });

    testWidgets('$kind keeps its barrier dismissal rule', (tester) async {
      final host = await _openDialog(tester, kind);
      await tester.tapAt(const Offset(2, 2));
      await tester.pumpAndSettle();
      final dismissible = kind == _DialogKind.information;
      expect(host.completions, dismissible ? 1 : 0);
      expect(host.observer.popped, hasLength(dismissible ? 1 : 0));
      expect(host.choices, isEmpty);
      expect(host.importCalls, 0);
      expect(host.syncCalls, 0);
      if (!dismissible) {
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
      }
    });
  }
}

enum _DialogKind { import, sync, information }

Future<_DialogHost> _openDialog(WidgetTester tester, _DialogKind kind) async {
  await initTestPreferences();
  final identity = LocalDataIdentity.authenticated('dialog-test-account');
  final database = AppDatabase.forTesting(
    NativeDatabase.memory(),
    localDataIdentity: identity,
  );
  addTearDown(database.close);
  final host = _DialogHost();
  final service = LegacyGuestWorkspaceService(
    targetIdentity: identity,
    targetDatabase: database,
    syncQueueManager: SyncQueueManager(database),
    ownershipGuard: SyncIdentityGuard(
      identity: identity,
      currentSupabaseUserId: () => identity.userId,
    ),
    replaceDatabase:
        ({
          required prepare,
          required install,
          required canResumePreviousDatabase,
          finalizeBeforeCommit,
          rollbackSidecars,
          onStage,
        }) async => const LocalDataPartitionOperationResult.success(),
    hasAnyRemoteSyncRows: () async => false,
    choiceWriter: (_, value) async {
      host.choices.add(value);
      return true;
    },
  );
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        localDataIdentityProvider.overrideWith(() => _Identity(identity)),
        localDataSyncConfirmationProvider.overrideWith(
          () => _Confirmation(identity),
        ),
        legacyGuestWorkspaceServiceProvider.overrideWithValue(service),
        legacyGuestWorkspaceSyncConfirmerProvider.overrideWithValue(() async {
          host.syncCalls++;
          return const LegacyGuestSyncConfirmationResult(
            outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
            enqueuedCount: 0,
          );
        }),
      ],
      navigatorObservers: [host.observer],
      child: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => unawaited(
              Navigator.of(context).push<bool>(
                MaterialPageRoute<bool>(
                  builder: (_) => Consumer(
                    builder: (context, ref, _) => Scaffold(
                      body: TextButton(
                        child: const Text('Dialog launcher'),
                        onPressed: () async {
                          if (kind == _DialogKind.sync) {
                            host.syncResult =
                                await showLegacyGuestSyncConfirmation(
                                  context: context,
                                  ref: ref,
                                );
                          } else {
                            await showLegacyGuestWorkspaceDetails(
                              context: context,
                              ref: ref,
                              detection: LegacyGuestWorkspaceDetection(
                                hasLegacyData: kind == _DialogKind.import,
                                rowCount: 1,
                                targetIsEmpty: true,
                                choice: null,
                              ),
                              importGuestWorkspace: () async {
                                host.importCalls++;
                                return const LegacyGuestImportResult(
                                  outcome: LegacyGuestImportOutcome
                                      .importedAwaitingSyncConfirmation,
                                );
                              },
                            );
                          }
                          host.completions++;
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
            child: const Text('Open page'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open page'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Dialog launcher'));
  await tester.pumpAndSettle();
  return host;
}

class _DialogHost {
  final observer = _PopObserver();
  final choices = <String>[];
  int completions = 0;
  int importCalls = 0;
  int syncCalls = 0;
  bool? syncResult;
}

class _PopObserver extends NavigatorObserver {
  final popped = <Route<dynamic>>[];
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    popped.add(route);
  }
}

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataIdentity build() => identity;
}

class _Confirmation extends LocalDataSyncConfirmationNotifier {
  _Confirmation(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataSyncConfirmationState build() =>
      LocalDataSyncConfirmationState(identity: identity, isRequired: false);
}
