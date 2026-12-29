// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('no-model CTA opens the full model picker directly', (
    tester,
  ) async {
    await initTestPreferences();
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) =>
              const Scaffold(body: ChatEmptyState(hasModel: false)),
        ),
        GoRoute(
          path: ModelSelectionRoute.path,
          builder: (_, _) => const Scaffold(body: Text('Model picker opened')),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [chatEnginePortProvider.overrideWithValue(null)],
        child: MaterialApp.router(
          routerConfig: router,
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('chat-model-setup-action')));
    await tester.pumpAndSettle();

    expect(find.text('Model picker opened'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
