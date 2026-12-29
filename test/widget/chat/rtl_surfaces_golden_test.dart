// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/add_to_chat_sheet.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/features/projects/presentation/widgets/runtime_project_move_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

enum _Surface { addToChat, rename, moveToProject, export, techInfo }

final _conversation = buildTestConversation(
  title: 'Trip to Split',
  createdAt: DateTime(2026, 9, 28, 10),
  updatedAt: DateTime(2026, 9, 28, 11),
);

Widget _home(_Surface surface, Conversation conversation) {
  if (surface == _Surface.addToChat) {
    return Builder(
      builder: (context) => Scaffold(
        backgroundColor: context.chroma.canvas,
        body: Align(
          alignment: Alignment.bottomCenter,
          child: Builder(
            builder: (context) => Material(
              color: context.chroma.surface,
              child: AddToChatSheet(
                onPickImage: () {},
                onTakePhoto: () {},
                onPickDocument: () {},
              ),
            ),
          ),
        ),
      ),
    );
  }
  return Builder(
    builder: (context) => Scaffold(
      backgroundColor: context.chroma.canvas,
      body: Consumer(
        builder: (context, ref, _) => TextButton(
          onPressed: () {
            final l10n = AppLocalizations.of(context)!;
            switch (surface) {
              case _Surface.rename:
                showRenameDialog(context, ref, conversation, l10n);
              case _Surface.moveToProject:
                showMoveToProjectSheet(context, ref, conversation);
              case _Surface.export:
                showExportOptions(context, ref, conversation, l10n);
              case _Surface.techInfo:
                showTechnicalInfo(context, conversation);
              case _Surface.addToChat:
                break;
            }
          },
          child: const Opacity(opacity: 0, child: Text('open')),
        ),
      ),
    ),
  );
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);
  for (final surface in _Surface.values) {
    testWidgets('${surface.name} RTL mobile golden', (tester) async {
      final rtlConversation = buildTestConversation(
        title: 'رحلة إلى سبليت',
        createdAt: _conversation.createdAt,
        updatedAt: _conversation.updatedAt,
      );
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...streamOverrides(
              projects: [
                buildTestProject(id: 7, name: 'رحلة إلى سبليت'),
                buildTestProject(id: 8, name: 'الرسالة'),
              ],
              settled: true,
            ),
            conversationProvider(
              1,
            ).overrideWithValue(AsyncData(rtlConversation)),
            conversationStatsProvider(1).overrideWithValue(
              AsyncData(
                ConversationStats(
                  messageCount: 12,
                  userMessages: 6,
                  assistantMessages: 6,
                  totalPromptTokens: 3100,
                  totalCompletionTokens: 1200,
                  totalCost: 0.27,
                  webSearchUsed: false,
                  searchCost: 0,
                ),
              ),
            ),
          ],
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            locale: const Locale('ar'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: AppTheme.fromSeed(
              AccentPresets.defaultSeed,
              Brightness.light,
            ),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                disableAnimations: true,
                textScaler: TextScaler.noScaling,
              ),
              child: child!,
            ),
            home: _home(surface, rtlConversation),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (surface != _Surface.addToChat) {
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
      }
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/${surface.name}_light_mobile_rtl.png'),
      );
    });
  }
}
