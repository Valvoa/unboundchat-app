// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/danger_zone_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/test_app.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/silent_error_log_capture.dart';

final class _DeleteController extends Mock implements SettingsSyncController {}

void main() {
  testWidgets('unreadable auth shows a logged section error', (tester) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          syncAuthProvider.overrideWith(
            (_) => throw StateError('private-canary'),
          ),
        ],
        child: Scaffold(body: ListView(children: dangerZoneSectionTiles())),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text("Couldn't load this section"), findsOneWidget);
    expect(find.text('Delete Account'), findsNothing);
    expect(tester.takeException(), isNull);
    logs.expectFailure(
      event: 'ui.render_section.degraded',
      source: 'settings_delete_account',
    );
  });

  for (final provider in ['anonymous', 'email', 'google', 'signed_out']) {
    testWidgets('late Danger Zone subscriber reflects $provider session', (
      tester,
    ) async {
      final auth = MockSyncAuthService();
      final events = StreamController<SyncAuthState>.broadcast(sync: true);
      addTearDown(events.close);
      final signedIn = provider != 'signed_out';
      final user = signedIn
          ? User(
              id: 'test-user',
              appMetadata: {'provider': provider},
              userMetadata: const {},
              aud: 'authenticated',
              email: provider == 'anonymous'
                  ? 'test@anon.unboundchat.app'
                  : 'test@example.invalid',
              createdAt: '2026-10-31T00:00:00Z',
            )
          : null;
      var state = signedIn
          ? SyncAuthState.authenticated
          : SyncAuthState.unauthenticated;
      when(() => auth.currentState).thenAnswer((_) => state);
      when(() => auth.currentUser).thenAnswer((_) => user);
      when(() => auth.isAuthenticated).thenAnswer((_) => signedIn);
      when(() => auth.authStateStream).thenAnswer((_) => events.stream);
      events.add(state);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await tester.pumpWidget(
        createTestApp(
          overrides: [syncAuthProvider.overrideWithValue(auth)],
          child: Scaffold(body: ListView(children: dangerZoneSectionTiles())),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Delete Account'), signedIn ? findsOne : findsNothing);
      if (!signedIn) {
        expect(
          lines.join('\n'),
          allOf(
            contains('event=settings.account_deletion_visibility.observed'),
            contains('reason=signed_out'),
          ),
        );
      } else {
        // A transient sync failure does not remove the authenticated account.
        state = SyncAuthState.error;
        events.add(state);
        await tester.pumpAndSettle();
        expect(find.text('Delete Account'), findsOne);

        events.addError(StateError('private-canary'));
        await tester.pumpAndSettle();
        expect(find.text('Delete Account'), findsOne);
        expect(tester.takeException(), isNull);
        expect(lines.join('\n'), isNot(contains('private-canary')));
      }
    });
  }

  Widget buildSubject(SubscriptionStatus status) {
    return createTestApp(
      overrides: [
        isSyncAuthenticatedProvider.overrideWithValue(true),
        syncAuthStateProvider.overrideWith(
          (_) => Stream.value(SyncAuthState.authenticated),
        ),
        subscriptionStatusProvider.overrideWithValue(AsyncData(status)),
      ],
      child: Scaffold(body: ListView(children: dangerZoneSectionTiles())),
    );
  }

  Future<void> openDeleteDialog(WidgetTester tester) async {
    await tester.tap(find.text('Delete Account'));
    await tester.pumpAndSettle();
  }

  for (final throwsFailure in [false, true]) {
    testWidgets(
      'delete failure exports a stable code (thrown: $throwsFailure)',
      (tester) async {
        final controller = _DeleteController();
        if (throwsFailure) {
          when(
            controller.deleteAccount,
          ).thenThrow(StateError('private-canary'));
        } else {
          when(controller.deleteAccount).thenAnswer(
            (_) async => const SettingsSyncAuthResult(
              success: false,
              error: 'private-canary',
              errorCode: 'remote_account_deletion_binding_mismatch',
              isNewUser: false,
            ),
          );
        }
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              syncAuthStateProvider.overrideWith(
                (_) => Stream.value(SyncAuthState.authenticated),
              ),
              subscriptionStatusProvider.overrideWithValue(
                AsyncData(
                  SubscriptionStatus.free(
                    verification: EntitlementVerification.reconciled,
                  ),
                ),
              ),
            ],
            child: Scaffold(body: ListView(children: dangerZoneSectionTiles())),
          ),
        );
        await tester.pumpAndSettle();
        await openDeleteDialog(tester);
        await tester.enterText(find.byType(TextField), 'DELETE');
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Delete Account'));
        await tester.pumpAndSettle();
        final code = throwsFailure
            ? 'account_deletion_failed'
            : 'remote_account_deletion_binding_mismatch';
        expect(
          lines,
          contains(
            allOf(
              contains('event=auth.account_deletion.failed'),
              contains('errorCode=$code'),
            ),
          ),
        );
        expect(find.text('Failed to delete account'), findsOneWidget);
        expect(lines.join('\n'), isNot(contains('private-canary')));
      },
    );
  }

  testWidgets(
    'ordinary deletion discloses retained Hermes chats before and after',
    (tester) async {
      final repository = MockConversationRepository();
      when(repository.deleteAllConversations).thenAnswer((_) async {});
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            conversationRepositoryProvider.overrideWithValue(repository),
            isSyncAuthenticatedProvider.overrideWithValue(false),
          ],
          child: Scaffold(body: ListView(children: dangerZoneSectionTiles())),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Delete Ordinary Chats'), findsOneWidget);
      expect(find.text('Hermes chats are kept'), findsOneWidget);
      await tester.tap(find.text('Delete Ordinary Chats'));
      await tester.pumpAndSettle();
      expect(find.text('Delete Ordinary Chats?'), findsOneWidget);
      expect(
        find.text(
          'Permanently delete ordinary chats, messages, and attachments. Hermes chats are kept. This cannot be undone.',
        ),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('delete-all-confirmation')),
        'DELETE',
      );
      await tester.pump();
      expect(find.widgetWithText(AppDialogButton, 'Delete All'), findsNothing);
      await tester.tap(
        find.widgetWithText(AppDialogButton, 'Delete Ordinary Chats'),
      );
      await tester.pumpAndSettle();
      verify(repository.deleteAllConversations).called(1);
      expect(
        find.text('Ordinary chats deleted. Hermes chats kept.'),
        findsOneWidget,
      );
    },
  );

  test('every locale discloses Hermes preservation', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final copy = lookupAppLocalizations(locale);
      expect(copy.permanentlyRemoveAllChatHistory, contains('Hermes'));
      expect(copy.deleteAllConversationsWarning, contains('Hermes'));
      expect(copy.allConversationsDeleted, contains('Hermes'));
    }
  });

  testWidgets('delete all stays gated until DELETE is typed', (tester) async {
    await tester.pumpWidget(
      buildSubject(
        SubscriptionStatus.free(
          verification: EntitlementVerification.reconciled,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Delete Ordinary Chats'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppDialogButton, 'Delete All'), findsNothing);
    final button = find.widgetWithText(
      AppDialogButton,
      'Delete Ordinary Chats',
    );
    expect(tester.widget<AppDialogButton>(button).onPressed, isNull);

    final field = find.byKey(const ValueKey('delete-all-confirmation'));
    await tester.enterText(field, 'delete');
    await tester.pump();
    expect(tester.widget<AppDialogButton>(button).onPressed, isNotNull);

    await tester.enterText(field, 'DELET');
    await tester.pump();
    expect(tester.widget<AppDialogButton>(button).onPressed, isNull);
  });

  testWidgets('Russian confirm button names ordinary chats', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('ru'),
        overrides: [isSyncAuthenticatedProvider.overrideWithValue(false)],
        child: Scaffold(body: ListView(children: dangerZoneSectionTiles())),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Удалить обычные чаты'));
    await tester.pumpAndSettle();
    expect(
      find.widgetWithText(AppDialogButton, 'Удалить обычные чаты'),
      findsOneWidget,
    );
    expect(find.widgetWithText(AppDialogButton, 'Удалить всё'), findsNothing);
  });

  testWidgets(
    'active auto-renewing payer sees billing warning and management action',
    (tester) async {
      await tester.pumpWidget(
        buildSubject(
          SubscriptionStatus(
            userId: 'payer',
            isPro: true,
            planId: 'pro_monthly',
            status: SubscriptionPlanStatus.active,
            expiresAt: DateTime.now().add(const Duration(days: 20)),
            autoRenewEnabled: true,
            verification: EntitlementVerification.reconciled,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await openDeleteDialog(tester);

      expect(
        find.textContaining(
          'Deleting your account does not cancel your store subscription',
        ),
        findsOneWidget,
      );
      expect(find.widgetWithText(TextButton, 'Manage Subscription'), findsOne);
    },
  );

  testWidgets('free account does not see subscription cancellation warning', (
    tester,
  ) async {
    await tester.pumpWidget(
      buildSubject(
        SubscriptionStatus.free(
          userId: 'free-user',
          verification: EntitlementVerification.reconciled,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await openDeleteDialog(tester);

    expect(
      find.textContaining(
        'Deleting your account does not cancel your store subscription',
      ),
      findsNothing,
    );
    expect(
      find.widgetWithText(TextButton, 'Manage Subscription'),
      findsNothing,
    );
  });
}
