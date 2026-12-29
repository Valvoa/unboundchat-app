// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/search_highlighted_text.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/shared/providers/easter_eggs_provider.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    AppLayoutClass.debugOverride = AppLayoutClass.desktop;
  });
  tearDown(() => AppLayoutClass.debugOverride = null);

  testWidgets('typing unbound in search finds the word egg', (tester) async {
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, isAppLockedProvider.overrideWithValue(false)],
        child: const SearchScreen(),
      ),
    );
    await tester.pump();
    final field = find.byType(TextField);
    await tester.enterText(field, 'unbound');
    await tester.pump();
    expect(
      ProviderScope.containerOf(tester.element(field)).read(easterEggsProvider),
      contains(EggId.word),
    );
  });

  testWidgets('down down enter opens the second result', (tester) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final older = await insertTestConversation(
      db,
      title: 'Alpha older',
      updatedAt: DateTime(2024, 1, 1),
    );
    await insertTestConversation(
      db,
      title: 'Alpha newer',
      updatedAt: DateTime(2024, 2, 1),
    );
    final router = GoRouter(
      initialLocation: '/search',
      routes: [
        GoRoute(
          path: '/search',
          pageBuilder: (_, _) => CustomTransitionPage(
            opaque: false,
            child: const SearchScreen(),
            transitionsBuilder: (_, _, _, child) => child,
          ),
        ),
        GoRoute(
          path: '/chat/:id',
          builder: (_, state) => Text('Opened ${state.pathParameters['id']}'),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: overrides,
        child: MaterialApp.router(
          routerConfig: router,
          theme: AppTheme.light,
          locale: const Locale('en'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
        ),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'Alpha');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.byType(SearchHighlightedText), findsNWidgets(2));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    final highlighted = find
        .ancestor(
          of: find.byType(SearchHighlightedText).last,
          matching: find.byType(ColoredBox),
        )
        .first;
    expect(
      tester.widget<ColoredBox>(highlighted).color,
      tester.element(highlighted).chroma.surfaceRaised,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Opened ${older.id}'), findsOneWidget);
  });

  testWidgets('escape closes the palette route', (tester) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final router = GoRouter(
      initialLocation: '/home',
      routes: [
        GoRoute(
          path: '/home',
          builder: (context, _) => Scaffold(
            body: TextButton(
              onPressed: () => context.push('/search'),
              child: const Text('Open search'),
            ),
          ),
        ),
        GoRoute(
          path: '/search',
          pageBuilder: (_, _) => CustomTransitionPage(
            opaque: false,
            child: const SearchScreen(),
            transitionsBuilder: (_, _, _, child) => child,
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: overrides,
        child: MaterialApp.router(
          routerConfig: router,
          theme: AppTheme.light,
          locale: const Locale('en'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
        ),
      ),
    );
    await tester.tap(find.text('Open search'));
    await tester.pumpAndSettle();
    expect(find.byType(SearchScreen), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(SearchScreen), findsNothing);
  });

  testWidgets('recent searches keep committed terms, not paused prefixes', (
    tester,
  ) async {
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await insertTestConversation(db, title: 'Ferry route');
    await tester.pumpWidget(
      createTestApp(overrides: overrides, child: const SearchScreen()),
    );
    await tester.pump();
    for (final prefix in ['fe', 'fer', 'ferry']) {
      await tester.enterText(find.byType(TextField), prefix);
      await tester.pump(const Duration(milliseconds: 350));
    }
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(find.byType(PillChip), findsNothing);
    await tester.enterText(find.byType(TextField), 'ferry');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate(
        (widget) => widget is PillChip && widget.label == 'ferry',
      ),
      findsOneWidget,
    );
  });

  testWidgets('keyboard highlight scrolls to a distant result', (tester) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    for (var i = 0; i < 30; i++) {
      await insertTestConversation(
        db,
        title: 'Alpha $i',
        updatedAt: DateTime(2024, 1, i + 1),
      );
    }
    await tester.pumpWidget(
      createTestApp(overrides: overrides, child: const SearchScreen()),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'Alpha');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    for (var i = 0; i < 27; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
    }
    await tester.pumpAndSettle();
    final results = tester.widget<ListView>(find.byType(ListView).last);
    expect(results.controller!.offset, greaterThan(0));
    final highlightedRow = find.byWidgetPredicate(
      (widget) => widget is SearchHighlightedText && widget.text == 'Alpha 3',
    );
    expect(highlightedRow, findsOneWidget);
    final top = tester.getTopLeft(highlightedRow).dy;
    expect(top, inInclusiveRange(0, tester.view.physicalSize.height));
  });
}
