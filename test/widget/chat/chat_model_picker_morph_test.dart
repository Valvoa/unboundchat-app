// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';

class _PickerLaunch extends ConsumerWidget {
  const _PickerLaunch();

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: TextButton(
      onPressed: () => openChatModelPicker(context, ref),
      child: const Text('Open picker'),
    ),
  );
}

void main() {
  testWidgets('picker pill morphs only for a different selected model', (
    tester,
  ) async {
    await initTestPreferences();
    final pick = ValueNotifier(testModelGpt4o);
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const _PickerLaunch()),
        GoRoute(
          path: ModelSelectionRoute.path,
          builder: (context, _) => Scaffold(
            body: TextButton(
              onPressed: () => context.pop(pick.value),
              child: const Text('Select model'),
            ),
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    // Catalog recovery now observes connectivity; keep the morph test offline
    // rather than starting platform probes and their recovery timers.
    final scope = ProviderContainer(
      overrides: [isOnlineProvider.overrideWithValue(false)],
    );
    addTearDown(scope.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp.router(
          routerConfig: router,
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
        ),
      ),
    );
    scope.read(selectedModelKeyProvider.notifier).state =
        testModelGpt4o.uniqueKey;

    Future<void> choose() async {
      await tester.tap(find.text('Open picker'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Select model'));
      await tester.pumpAndSettle();
    }

    await choose();
    expect(scope.read(modelPillMorphTickProvider), 0);
    pick.value = testModelClaude35;
    await choose();
    expect(scope.read(modelPillMorphTickProvider), 1);
    await choose();
    expect(scope.read(modelPillMorphTickProvider), 1);
    await tester.pumpWidget(const SizedBox.shrink());
    scope.dispose();
    await tester.pump();
  });
}
