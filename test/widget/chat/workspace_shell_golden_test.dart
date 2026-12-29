// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/core/database/database.dart' show Conversation;
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_unread_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/adaptive_workspace_shell.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/app_surface.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/test_data_builders.dart';

void testShellWidgets(String description, WidgetTesterCallback callback) {
  testWidgets(description, (tester) async {
    try {
      await callback(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    }
  });
}

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
  });

  final now = DateTime(2026, 7, 14, 18);
  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testShellWidgets(
        '${brightness.name} ${formFactor.name} workspace shell golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          await _cacheWorkspaceAssets(tester);

          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              ...overrides,
              chatNowProvider.overrideWithValue(now),
              ...streamOverrides(settled: true),
            ],
            home: AdaptiveWorkspaceShell(
              location: Uri.parse('/chat/42'),
              child: formFactor.isDesktop
                  ? const _DesktopWorkspacePreview()
                  : const ConversationsListScreen(),
            ),
          );

          await expectLater(
            find.byType(AdaptiveWorkspaceShell),
            matchesGoldenFile(
              'goldens/workspace_shell_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );
    }
  }

  for (final brightness in Brightness.values) {
    for (final shell in [
      'phone',
      'desktop',
      'desktop_half_collapsed',
      'tablet_split',
    ]) {
      testShellWidgets('${brightness.name} $shell Open Rail shell', (
        tester,
      ) async {
        final desktop = shell.startsWith('desktop');
        final size = switch (shell) {
          'phone' => const Size(412, 892),
          'desktop_half_collapsed' => const Size(840, 800),
          'tablet_split' => const Size(884, 1104),
          _ => const Size(1280, 800),
        };
        tester.view.devicePixelRatio = 2;
        tester.view.physicalSize = size * 2;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final conversations = _shellConversations(now);
        final streams = streamOverrides(
          conversations: conversations,
          conversationsWithoutFolder: conversations,
          settled: true,
        )..removeLast(); // Replace the default empty preview fixture below.

        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: desktop
              ? DesignGoldenFormFactor.desktop
              : DesignGoldenFormFactor.mobile,
          overrides: [
            ...overrides,
            chatNowProvider.overrideWithValue(now),
            ..._withUnread(streams, conversations),
            for (final conversation in conversations)
              lastMessagePreviewProvider(conversation.id).overrideWithValue(
                const AsyncData('Notes from the latest conversation'),
              ),
          ],
          home: AdaptiveWorkspaceShell(
            location: Uri.parse('/chat/1'),
            child: desktop || shell == 'tablet_split'
                ? const _DesktopWorkspacePreview()
                : const ConversationsListScreen(),
          ),
        );

        await expectLater(
          find.byType(AdaptiveWorkspaceShell),
          matchesGoldenFile('goldens/shell_${shell}_${brightness.name}.png'),
        );
      });
    }
  }

  testShellWidgets('RTL phone Open Rail shell', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final conversations = _shellConversations(now);
    final streams = streamOverrides(
      conversations: conversations,
      conversationsWithoutFolder: conversations,
      settled: true,
    )..removeLast();
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [
        ...overrides,
        chatNowProvider.overrideWithValue(now),
        ..._withUnread(streams, conversations),
        for (final conversation in conversations)
          lastMessagePreviewProvider(conversation.id).overrideWithValue(
            const AsyncData('Notes from the latest conversation'),
          ),
      ],
      home: Builder(
        builder: (context) => Localizations.override(
          context: context,
          locale: const Locale('ar'),
          child: Directionality(
            textDirection: TextDirection.rtl,
            child: AdaptiveWorkspaceShell(
              location: Uri.parse('/'),
              child: const ConversationsListScreen(),
            ),
          ),
        ),
      ),
    );
    await expectLater(
      find.byType(AdaptiveWorkspaceShell),
      matchesGoldenFile('goldens/shell_phone_light_rtl.png'),
    );
  });
}

/// The fixture shows every fourth chat with an unread reply, as it did when
/// unread was derived from the row; rows now read it from the projection.
List<Override> _withUnread(
  List<Override> overrides,
  List<Conversation> conversations,
) => [
  for (final override in overrides)
    if (override.origin != unseenLocalConversationIdsProvider) override,
  unseenLocalConversationIdsProvider.overrideWithValue(
    AsyncData({
      for (final conversation in conversations)
        if (conversation.lastReadAt == null) conversation.id,
    }),
  ),
];

List<Conversation> _shellConversations(DateTime now) => [
  for (var i = 0; i < 27; i++)
    buildTestConversation(
      id: i + 1,
      title: 'Conversation ${i + 1}: research and planning notes',
      emoji: i.isEven ? '📚' : '💻',
      updatedAt: now.subtract(Duration(minutes: i * 15)),
      lastReadAt: i % 4 == 0 ? null : now,
      isBookmarked: i == 2 || i == 8,
    ),
];

Future<void> _cacheWorkspaceAssets(WidgetTester tester) async {
  late BuildContext imageContext;
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Builder(
        builder: (context) {
          imageContext = context;
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  await tester.runAsync(
    () =>
        precacheImage(const AssetImage('assets/icons/logo.png'), imageContext),
  );
}

class _DesktopWorkspacePreview extends StatelessWidget {
  const _DesktopWorkspacePreview();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.chroma.canvas,
      body: AppCanvas(
        child: Column(
          children: [
            AppSurface(
              level: AppSurfaceLevel.chrome,
              borderRadius: BorderRadius.zero,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.l,
                vertical: AppSpacing.m,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Product direction',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: context.chroma.textPrimary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.more_horiz_rounded,
                    color: context.chroma.textTertiary,
                  ),
                ],
              ),
            ),
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.xl),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          'One routed workspace',
                          textAlign: TextAlign.center,
                          style: AppTypography.displaySerif.copyWith(
                            color: context.chroma.textPrimary,
                            fontSize: 34,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.s),
                        Text(
                          'Conversation, search, and new-chat destinations keep the same navigation frame.',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(color: context.chroma.textSecondary),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
