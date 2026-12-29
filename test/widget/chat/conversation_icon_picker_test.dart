// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_choice.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon_picker.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';
import '../../helpers/design_golden_harness.dart';

void testIconWidgets(String description, WidgetTesterCallback callback) {
  testWidgets(description, (tester) async {
    try {
      await callback(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    }
  });
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  late AppDatabase db;
  late ConversationRepositoryImpl repository;
  late Conversation conversation;

  setUp(() async {
    await initTestPreferences();
    db = createTestDatabase();
    repository = ConversationRepositoryImpl(db);
    final chat = await repository.createConversation(title: 'Weekend plans');
    await repository.updateTitleAndEmoji(
      chat.id,
      chat.title,
      'phosphor:compass@amber',
    );
    await repository.updateIcon(chat.id, 'phosphor:heart@amber');
    conversation = (await repository.getConversation(chat.id))!;
  });
  tearDown(() async {
    PlatformUI.debugIsDesktopOverride = null;
    await db.close();
  });

  Widget subject({
    bool menu = false,
    ThemeData? theme,
    Locale locale = const Locale('en'),
    double textScale = 1,
  }) => createTestApp(
    theme: theme,
    locale: locale,
    overrides: [
      conversationRepositoryProvider.overrideWithValue(repository),
      liveConversationProvider(conversation.id).overrideWith(
        (_) => repository.watchAllConversations().map(
          (rows) => rows.where((row) => row.id == conversation.id).firstOrNull,
        ),
      ),
    ],
    child: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: true,
          textScaler: TextScaler.linear(textScale),
        ),
        child: AppCanvas(
          child: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                key: const ValueKey('open'),
                onPressed: () {
                  if (menu) {
                    showConversationContextMenu(
                      context,
                      ref,
                      const Offset(20, 60),
                      conversation,
                      AppLocalizations.of(context)!,
                    );
                  } else {
                    showConversationIconPicker(context, ref, conversation);
                  }
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Future<void> open(WidgetTester tester, {bool menu = false}) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(subject(menu: menu));
    await tester.tap(find.byKey(const ValueKey('open')));
    await tester.pumpAndSettle();
    if (menu) {
      await tester.tap(find.text('Change icon'));
      await tester.pumpAndSettle();
    }
  }

  for (final desktop in [false, true]) {
    testIconWidgets(
      'context menu picks and restores an icon, desktop=$desktop',
      (tester) async {
        PlatformUI.debugIsDesktopOverride = desktop;
        await open(tester, menu: true);
        expect(find.byType(ConversationIconPicker), findsOneWidget);
        final icons = tester
            .widgetList<Interactive>(
              find.descendant(
                of: find.byType(ConversationIconPicker),
                matching: find.byType(Interactive),
              ),
            )
            .where(
              (widget) =>
                  widget.key?.toString().contains('conversation-icon-') ??
                  false,
            )
            .toList();
        expect(icons, hasLength(phosphorIconNames().length));
        final semantics = tester.ensureSemantics();
        expect(
          tester.getSemantics(
            find.byKey(const ValueKey('conversation-icon-heart')),
          ),
          matchesSemantics(
            label: 'Heart',
            isButton: true,
            isSelected: true,
            hasSelectedState: true,
            hasEnabledState: true,
            isEnabled: true,
            isFocusable: true,
            hasTapAction: true,
            hasFocusAction: true,
          ),
        );
        semantics.dispose();
        for (final icon in icons) {
          final size = tester.getSize(find.byKey(icon.key!));
          expect(size.width, greaterThanOrEqualTo(44));
          expect(size.height, greaterThanOrEqualTo(44));
        }
        await tester.tap(find.byKey(const ValueKey('conversation-icon-house')));
        await tester.pumpAndSettle();
        final saved = (await repository.getConversation(conversation.id))!;
        expect(
          ConversationIconChoice.displayIcon(saved.emoji),
          'phosphor:house@amber',
        );
        expect(find.byType(ConversationIconPicker), findsNothing);
        await open(tester);
        await tester.tap(find.text('Automatic'));
        await tester.pumpAndSettle();
        expect(
          (await repository.getConversation(conversation.id))!.emoji,
          'phosphor:compass@amber',
        );
      },
    );
  }

  test('every locale names every icon rather than using the fallback', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      expect(l10n.conversationIconAutomaticDescription, isNotEmpty);
      if (locale.languageCode != 'en') {
        expect(
          l10n.conversationIconAutomaticDescription,
          isNot('Use the icon the AI picked for this chat'),
          reason: '$locale',
        );
      }
      for (final name in phosphorIconNames()) {
        final label = l10n.conversationIconName(name.replaceAll('-', '_'));
        expect(label, isNotEmpty, reason: '$locale $name');
        expect(label, isNot(l10n.icon), reason: '$locale $name');
      }
    }
  });

  testIconWidgets('selected tile has its own accent border and one glyph', (
    tester,
  ) async {
    await open(tester);
    BoxDecoration decoration(String name) =>
        tester
                .widget<Container>(
                  find.descendant(
                    of: find.byKey(ValueKey('conversation-icon-$name')),
                    matching: find.byWidgetPredicate(
                      (widget) =>
                          widget is Container &&
                          widget.decoration is BoxDecoration &&
                          (widget.decoration! as BoxDecoration).border != null,
                    ),
                  ),
                )
                .decoration!
            as BoxDecoration;
    final selected = decoration('heart');
    final idle = decoration('house');
    final context = tester.element(find.byType(ConversationIconPicker));
    expect(selected.border!.top.color, context.chroma.accent);
    expect(selected.border!.top.width, greaterThan(idle.border!.top.width));
    expect(selected.color, hueColorsFor(HueToken.amber).background);
    expect(idle.color, selected.color);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('conversation-icon-heart')),
        matching: find.byType(ConversationIconTile),
      ),
      findsNothing,
    );
  });

  for (final locale in [const Locale('en'), const Locale('ar')]) {
    testIconWidgets('grid fills and centres at 412 px, locale=$locale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      PlatformUI.debugIsDesktopOverride = false;
      await tester.pumpWidget(subject(locale: locale));
      await tester.tap(find.byKey(const ValueKey('open')));
      await tester.pumpAndSettle();
      final first = tester.getRect(
        find.byKey(const ValueKey('conversation-icon-chats')),
      );
      final topRow = [
        for (final name in phosphorIconNames())
          tester.getRect(find.byKey(ValueKey('conversation-icon-$name'))),
      ].where((rect) => (rect.top - first.top).abs() < 1).toList();
      final left = topRow
          .map((rect) => rect.left)
          .reduce((a, b) => a < b ? a : b);
      final right = topRow
          .map((rect) => rect.right)
          .reduce((a, b) => a > b ? a : b);
      expect(left, closeTo(412 - right, 1));
      expect(first.width, greaterThanOrEqualTo(48));
      expect(first.height, closeTo(first.width, 1));
    });
  }

  testIconWidgets('Automatic card explains what it restores', (tester) async {
    await open(tester);
    expect(
      tester.widget<OptionCard>(find.byType(OptionCard)).description,
      'Use the icon the AI picked for this chat',
    );
    expect(
      find.text('Use the icon the AI picked for this chat'),
      findsOneWidget,
    );
  });

  testIconWidgets('scrolls to the last icon and can cancel without a write', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    tester.view.physicalSize = const Size(412, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await open(tester);
    await tester.tap(find.bySemanticsLabel('Cancel'));
    await tester.pumpAndSettle();
    expect(
      (await repository.getConversation(conversation.id))!.emoji,
      conversation.emoji,
    );
    await open(tester);
    final robot = find.byKey(const ValueKey('conversation-icon-robot'));
    await tester.ensureVisible(robot);
    await tester.pumpAndSettle();
    await tester.tap(robot);
    await tester.pumpAndSettle();
    expect(
      ConversationIconChoice.displayIcon(
        (await repository.getConversation(conversation.id))!.emoji,
      ),
      'phosphor:robot@amber',
    );
  });

  testIconWidgets('keyboard focus picks an icon', (tester) async {
    PlatformUI.debugIsDesktopOverride = true;
    await open(tester);
    final tile = find.byKey(const ValueKey('conversation-icon-house'));
    final focus = Focus.of(
      tester.element(
        find.descendant(of: tile, matching: find.byType(Container)).first,
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(
      ConversationIconChoice.displayIcon(
        (await repository.getConversation(conversation.id))!.emoji,
      ),
      'phosphor:house@amber',
    );
  });

  testIconWidgets('busy and failed saves keep the picker open', (tester) async {
    final gate = Completer<bool>();
    String? chosen;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          liveConversationProvider(
            conversation.id,
          ).overrideWith((_) => Stream.value(conversation)),
        ],
        child: Scaffold(
          body: ConversationIconPicker(
            conversation: conversation,
            onSelected: (icon) {
              chosen = icon;
              return gate.future;
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('conversation-icon-house')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('conversation-icon-heart')));
    expect(chosen, 'phosphor:house@amber');
    gate.complete(false);
    await tester.pumpAndSettle();
    expect(find.byType(ConversationIconPicker), findsOneWidget);
    expect(
      tester
          .widget<Interactive>(
            find.byKey(const ValueKey('conversation-icon-heart')),
          )
          .enabled,
      isTrue,
    );
  });

  for (final (name, size, desktop, theme, locale, scale) in [
    (
      'light_phone',
      const Size(412, 915),
      false,
      AppTheme.light,
      const Locale('en'),
      1.0,
    ),
    (
      'dark_phone',
      const Size(412, 915),
      false,
      AppTheme.dark,
      const Locale('en'),
      1.0,
    ),
    (
      'light_rtl_scale2',
      const Size(412, 915),
      false,
      AppTheme.light,
      const Locale('ar'),
      2.0,
    ),
    (
      'light_scale2_phone',
      const Size(412, 915),
      false,
      AppTheme.light,
      const Locale('en'),
      2.0,
    ),
    (
      'dark_desktop',
      const Size(1280, 900),
      true,
      AppTheme.dark,
      const Locale('en'),
      1.0,
    ),
    (
      'light_tablet',
      const Size(800, 1100),
      false,
      AppTheme.light,
      const Locale('en'),
      1.0,
    ),
    (
      'light_half',
      const Size(640, 720),
      true,
      AppTheme.light,
      const Locale('en'),
      1.0,
    ),
    (
      'light_cyan_phone',
      const Size(412, 915),
      false,
      AppTheme.fromSeed(const Color(0xFF06B6D4), Brightness.light),
      const Locale('en'),
      1.0,
    ),
    (
      'dark_amber_phone',
      const Size(412, 915),
      false,
      AppTheme.fromSeed(const Color(0xFFE0A030), Brightness.dark),
      const Locale('en'),
      1.0,
    ),
  ]) {
    testIconWidgets('golden $name', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      PlatformUI.debugIsDesktopOverride = desktop;
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        subject(theme: theme, locale: locale, textScale: scale),
      );
      await tester.tap(find.byKey(const ValueKey('open')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/conversation_icon_picker_$name.png'),
      );
    });
  }
}
