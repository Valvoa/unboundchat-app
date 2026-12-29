// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_types.dart';

import '../../helpers/test_app.dart';

class _Auth extends Mock implements SyncAuthService {}

void main() {
  setUp(initTestPreferences);
  final l10n = AppLocalizationsEn();
  for (final outcome in [
    'sent',
    'offline',
    'failed',
    'timeout',
    'rateLimited',
  ]) {
    testWidgets('reset request shows $outcome and keeps retry available', (
      tester,
    ) async {
      final auth = _Auth();
      when(
        () => auth.sendPasswordResetEmail('fixture@fixture.invalid'),
      ).thenAnswer((_) async {
        if (outcome == 'offline') {
          throw const SyncReasonException(
            SyncStatusReason.networkErrorWillRetry,
          );
        }
        if (outcome == 'timeout') {
          throw TimeoutException('fixture timeout');
        }
        if (outcome == 'rateLimited') {
          throw const AuthApiException('fixture limit', statusCode: '429');
        }
        return outcome == 'sent';
      });
      await tester.pumpWidget(
        createTestApp(
          overrides: [syncAuthProvider.overrideWithValue(auth)],
          child: const EmailAuthScreen(),
        ),
      );
      await tester.pump();
      await tester.enterText(
        find.byType(TextFormField).first,
        'fixture@fixture.invalid',
      );
      final forgot = find.byWidgetPredicate(
        (w) => w is Interactive && w.semanticLabel == l10n.forgotPassword,
      );
      await tester.ensureVisible(forgot);
      await tester.tap(forgot);
      await tester.pumpAndSettle();
      expect(
        find.text(switch (outcome) {
          'sent' => l10n.passwordResetSent,
          'offline' => l10n.noInternetConnection,
          'timeout' => l10n.hermesProblemTimedOut,
          'rateLimited' => l10n.agentFailureRateLimitedNotice,
          _ => l10n.passwordResetFailed,
        }),
        findsOneWidget,
      );
      expect(tester.widget<Interactive>(forgot).onTap, isNotNull);
      expect(tester.takeException(), isNull);
    });
  }
}
