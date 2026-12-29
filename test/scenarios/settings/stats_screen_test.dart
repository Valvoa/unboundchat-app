// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/settings/data/stats_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/stats_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/stats_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('StatsScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    for (final locale in [const Locale('en'), const Locale('ru')]) {
      for (final layout in [
        (400.0, Brightness.dark, 1.3, true, AccentPresets.all[5].color),
        (720.0, Brightness.light, 1.0, false, AccentPresets.all.first.color),
        (1200.0, Brightness.dark, 1.0, false, AccentPresets.all[6].color),
      ]) {
        testWidgets(
          'spend labels and grouped counts in $locale / ${layout.$1}',
          (tester) async {
            await tester.binding.setSurfaceSize(Size(layout.$1, 1600));
            addTearDown(() => tester.binding.setSurfaceSize(null));
            final (overrides: overrides, db: _) = createTestOverrides();
            await pumpScreen(
              tester,
              child: Builder(
                builder: (context) => Theme(
                  data: AppTheme.fromSeed(layout.$5, layout.$2),
                  child: MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                      textScaler: TextScaler.linear(layout.$3),
                      disableAnimations: layout.$4,
                    ),
                    child: const StatsScreen(),
                  ),
                ),
              ),
              locale: locale,
              overrides: [
                ...overrides,
                ...streamOverrides(),
                usageStatsProvider.overrideWith(
                  (_) async => const UsageStats(
                    totalConversations: 2920,
                    totalMessages: 2920,
                    messagesByRole: {
                      MessageRole.user: 1171,
                      MessageRole.assistant: 1749,
                    },
                    messagesByModel: {'model': 1749},
                    conversationsByDate: {},
                    totalTokens: 25892326,
                    tokensByProvider: {
                      'openrouter': ProviderTokenStats(
                        promptTokens: 25000000,
                        completionTokens: 892326,
                        totalTokens: 25892326,
                        messageCount: 1,
                      ),
                    },
                    bookmarkedCount: 0,
                  ),
                ),
                openRouterBalanceProvider.overrideWith(
                  (_) async => OpenRouterBalance(
                    limitRemaining: layout.$1 == 1200 ? 18.64 : null,
                    usage: 20,
                    usageDaily: 1,
                    usageWeekly: 4,
                    usageMonthly: 12,
                    isFreeTier: false,
                  ),
                ),
              ],
            );
            await tester.pump(const Duration(seconds: 2));
            final l10n = await AppLocalizations.delegate.load(locale);
            expect(find.text(l10n.apiBalance.toUpperCase()), findsNothing);
            expect(
              find.text(l10n.available),
              layout.$1 == 1200 ? findsOneWidget : findsNothing,
            );
            expect(
              find.text('${l10n.totalCost} · ${l10n.thisMonth}'),
              findsOneWidget,
            );
            expect(
              find.text(
                NumberFormat.decimalPattern(locale.toString()).format(1171),
              ),
              findsOneWidget,
            );
            expect(
              find.text(
                NumberFormat.decimalPattern(locale.toString()).format(1749),
              ),
              findsOneWidget,
            );
            expect(
              find.text(
                NumberFormat.compact(
                  locale: locale.toString(),
                ).format(25892326),
              ),
              findsWidgets,
            );
            expect(find.text(l10n.syncProgressMessages(1)), findsOneWidget);
            final money = NumberFormat.currency(
              locale: locale.toString(),
              name: 'USD',
              symbol: r'$',
              decimalDigits: 2,
            );
            expect(find.text(money.format(12)), findsOneWidget);
            await tester.tap(find.text(l10n.today));
            await tester.pumpAndSettle();
            expect(
              find.text('${l10n.totalCost} · ${l10n.today}'),
              findsOneWidget,
            );
            expect(find.text(money.format(1)), findsOneWidget);
            expect(tester.takeException(), isNull);
          },
        );
      }
    }

    // Regression for #2322: the top bar used to carry a "Reset Stats" trash
    // action that wiped every chat, agent chats included, behind a plain
    // dialog. Wiping chats belongs to the Danger zone only.
    testWidgets('top bar offers Refresh and no chat-wiping reset action', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      var statsLoads = 0;
      var balanceLoads = 0;
      await pumpScreen(
        tester,
        child: const StatsScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          usageStatsProvider.overrideWith((_) async {
            statsLoads++;
            return const UsageStats(
              totalConversations: 3,
              totalMessages: 7,
              messagesByRole: {MessageRole.user: 3, MessageRole.assistant: 4},
              messagesByModel: {'model': 4},
              conversationsByDate: {},
              totalTokens: 120,
              tokensByProvider: {},
              bookmarkedCount: 0,
            );
          }),
          openRouterBalanceProvider.overrideWith((_) async {
            balanceLoads++;
            return null;
          }),
        ],
      );
      await tester.pumpAndSettle();
      final l10n = await AppLocalizations.delegate.load(const Locale('en'));

      expect(find.byTooltip(l10n.resetStats), findsNothing);
      expect(find.byIcon(AppIcons.deleteOutline), findsNothing);
      expect(find.byTooltip(l10n.refresh), findsOneWidget);
      expect(statsLoads, 1);
      expect(balanceLoads, 1);

      await tester.tap(find.byTooltip(l10n.refresh));
      await tester.pumpAndSettle();

      expect(statsLoads, 2);
      expect(balanceLoads, 2);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text(l10n.conversations), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const StatsScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'StatsScreen',
      );
    });
  });
}
