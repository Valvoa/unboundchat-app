// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show PointerDeviceKind, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/sidebar_collapse_preference.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar_rail.dart';
import 'package:unboundchat/features/chat/presentation/desktop/sidebar_toggle.dart';
import 'package:unboundchat/features/chat/presentation/widgets/adaptive_workspace_shell.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

const _key = 'sidebar_manual_collapse_v1';
const _portrait = Size(800, 1280);
const _landscape = Size(1280, 800);
final _collapse = find.byTooltip('Collapse sidebar');
final _expand = find.byTooltip('Expand sidebar');
final _chat = find.byKey(const ValueKey('routed-chat'));

void main() {
  setUp(initTestPreferences);

  for (final (name, size) in [
    ('portrait', _portrait),
    ('landscape', _landscape),
  ]) {
    _testWorkspace(
      'tablet $name gives chat the full window width and restores the sidebar',
      (tester) async {
        await _mount(tester, size);
        _expectShown(tester);
        final routedElement = tester.element(_chat);
        await tester.tap(_collapse);
        await tester.pump();
        _expectHidden(tester);
        expect(tester.element(_chat), same(routedElement));
        await tester.tap(_expand);
        await tester.pump();
        _expectShown(tester);
        expect(tester.element(_chat), same(routedElement));
      },
    );
    _testWorkspace('tablet $name puts Expand before the model picker in RTL', (
      tester,
    ) async {
      await _mount(tester, size, locale: const Locale('ar'));
      final l10n = AppLocalizations.of(tester.element(_chat))!;
      await tester.tap(find.byTooltip(l10n.collapseSidebar));
      await tester.pump();
      _expectHidden(tester, rtl: true);
    });
  }

  _testWorkspace('tablet without a saved choice starts with its full sidebar', (
    tester,
  ) async {
    await _mount(tester, _portrait);
    expect((await SharedPreferences.getInstance()).containsKey(_key), isFalse);
    _expectShown(tester);
  });

  _testWorkspace(
    'a fresh provider container reloads both saved tablet choices',
    (tester) async {
      final first = await _mount(tester, _portrait);
      await tester.tap(_collapse);
      await tester.pump();
      _expectHidden(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      SharedPreferences.resetStatic();

      final second = await _mount(tester, _landscape);
      expect(second, isNot(same(first)));
      expect((await SharedPreferences.getInstance()).getBool(_key), isTrue);
      _expectHidden(tester);
      await tester.tap(_expand);
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      SharedPreferences.resetStatic();

      final third = await _mount(tester, _portrait);
      expect(third, isNot(same(second)));
      expect((await SharedPreferences.getInstance()).getBool(_key), isFalse);
      _expectShown(tester);
    },
  );

  _testWorkspace('rotating the tablet keeps its manual sidebar choice', (
    tester,
  ) async {
    await _mount(tester, _portrait);
    await tester.tap(_collapse);
    await tester.pump();
    tester.view.physicalSize = _landscape;
    await tester.pump();
    _expectHidden(tester);
    await tester.tap(_expand);
    await tester.pump();
    tester.view.physicalSize = _portrait;
    await tester.pump();
    _expectShown(tester);
  });

  _testWorkspace('a late preference read cannot undo a newer tablet tap', (
    tester,
  ) async {
    await initTestPreferences(values: {_key: false});
    final prefs = await SharedPreferences.getInstance();
    final pending = Completer<SharedPreferences>();
    final container = await _mount(
      tester,
      _portrait,
      overrides: [
        sidebarPreferencesLoaderProvider.overrideWithValue(
          () => pending.future,
        ),
      ],
    );
    _expectShown(tester);
    await tester.tap(_collapse);
    await tester.pump();
    _expectHidden(tester);
    final changes = <bool?>[];
    final subscription = container.listen(
      sidebarManualCollapseProvider,
      (_, next) => changes.add(next),
    );
    addTearDown(subscription.close);
    pending.complete(prefs);
    await tester.pump();
    _expectHidden(tester);
    expect(changes, isEmpty);
    expect(prefs.getBool(_key), isTrue);
  });

  _testWorkspace(
    'tablet toggle exposes its state and hits at the 44 px edges',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await _mount(tester, _portrait);

        for (final (label, expanded) in [
          ('Collapse sidebar', Tristate.isTrue),
          ('Expand sidebar', Tristate.isFalse),
        ]) {
          final control = find.bySemanticsLabel(label);
          expect(control, findsOneWidget);
          final node = tester.getSemantics(control);
          expect(node.flagsCollection.isExpanded, expanded);
          expect(node.flagsCollection.isButton, isTrue);
          expect(
            node.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          expect(node.rect.size, const Size.square(44));
          await tester.tapAt(tester.getTopLeft(control) + const Offset(1, 1));
          await tester.pump();
        }
        _expectShown(tester);
      } finally {
        handle.dispose();
      }
    },
  );

  _testWorkspace(
    'Enter and Space toggle the sidebar and transfer keyboard focus',
    (tester) async {
      await _mount(tester, _landscape);
      final initialFocus = tester
          .widget<SidebarToggle>(find.byType(SidebarToggle))
          .focusNode!;
      for (var i = 0; i < 24 && !initialFocus.hasPrimaryFocus; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      expect(initialFocus.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump();
      _expectHidden(tester);
      final expandFocus = tester
          .widget<SidebarToggle>(find.byType(SidebarToggle))
          .focusNode!;
      expect(expandFocus.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      await tester.pump();
      _expectShown(tester);
      expect(initialFocus.hasPrimaryFocus, isTrue);
    },
  );

  for (final (platform, desktop, pointer) in [
    ('desktop', true, PointerDeviceKind.mouse),
    ('tablet', false, PointerDeviceKind.touch),
  ]) {
    for (final (action, startHidden, toggle, opposite) in [
      ('Collapse', false, _collapse, _expand),
      ('Expand', true, _expand, _collapse),
    ]) {
      _testWorkspace('$platform pointer $action keeps composer focus', (
        tester,
      ) async {
        await initTestPreferences(values: {_key: startHidden});
        await _mount(tester, _landscape, desktop: desktop, composer: true);
        final editable = find.descendant(
          of: find.byType(ChatInput),
          matching: find.byType(EditableText),
        );
        await tester.tap(editable);
        await tester.pump();
        final field = tester.widget<EditableText>(editable);
        expect(field.focusNode.hasPrimaryFocus, isTrue);

        await tester.tap(toggle, kind: pointer);
        await tester.pump();
        await tester.pump();
        expect(opposite, findsOneWidget);
        expect(field.focusNode.hasPrimaryFocus, isTrue);
        expect(tester.testTextInput.hasAnyClients, isTrue);
        tester.testTextInput.enterText('Keep writing');
        await tester.pump();
        expect(field.controller.text, 'Keep writing');
      });
    }
  }

  _testWorkspace('phone ignores a saved choice and exposes no sidebar toggle', (
    tester,
  ) async {
    await initTestPreferences(values: {_key: true});
    await _mount(tester, const Size(412, 892));
    expect(find.byType(SidebarToggle), findsNothing);
    expect(find.byType(ChatSidebar), findsNothing);
    expect(find.byType(ChatSidebarRail), findsNothing);
    expect(_chat, findsOneWidget);
  });

  _testWorkspace('desktop defaults to the rail at 899 px and full at 900 px', (
    tester,
  ) async {
    await _mount(tester, const Size(899, 800), desktop: true);
    expect(tester.getSize(find.byType(ChatSidebarRail)).width, 64);
    expect(tester.getSize(_expand).height, AppLayout.iconButton);
    tester.view.physicalSize = const Size(900, 800);
    await tester.pump();
    expect(tester.getSize(find.byType(ChatSidebar)).width, 280);
    expect(tester.getSize(_collapse), const Size.square(AppLayout.iconButton));
  });
  _testWorkspace(
    'desktop rail edges still select the recent chat and Settings',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(899, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final recent = buildTestConversation(id: 42, title: 'Recent chat');
      final actions = <String>[];

      await pumpDesignGolden(
        tester,
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.desktop,
        overrides: streamOverrides(conversations: [recent], settled: true),
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 64,
            child: ChatSidebarRail(
              selectedConversationId: null,
              onSelectConversation: (id) => actions.add('chat $id'),
              onNewChat: () {},
              onOpenSearch: () {},
              onOpenSettings: () => actions.add('settings'),
              onExpand: () => actions.add('expand'),
            ),
          ),
        ),
      );

      final chat = tester.getRect(find.byTooltip('Recent chat'));
      final list = find.byType(ListView);
      final originalBottom = tester.getRect(list).bottom;
      final clippedBottom = chat.center.dy;
      tester.view.physicalSize = Size(
        899,
        800 - originalBottom + clippedBottom,
      );
      await tester.pump();

      final viewport = tester.getRect(list);
      final settings = tester.getRect(find.byTooltip('Settings'));
      expect(viewport.bottom, clippedBottom);
      for (final inset in [0.5, 1.5]) {
        await tester.tapAt(Offset(settings.center.dx, settings.top + inset));
        await tester.tapAt(Offset(chat.center.dx, viewport.bottom - inset));
      }
      expect(actions, ['settings', 'chat 42', 'settings', 'chat 42']);
    },
  );
}

void _testWorkspace(String name, WidgetTesterCallback body) {
  testWidgets(name, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    }
  });
}

Future<ProviderContainer> _mount(
  WidgetTester tester,
  Size size, {
  bool desktop = false,
  bool composer = false,
  Locale locale = const Locale('en'),
  List<Override> overrides = const [],
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  final fixture = createTestOverrides();
  addTearDown(fixture.db.close);
  await pumpDesignGolden(
    tester,
    brightness: Brightness.light,
    tickerModeEnabled: true,
    locale: locale,
    formFactor: desktop
        ? DesignGoldenFormFactor.desktop
        : DesignGoldenFormFactor.mobile,
    overrides: [
      ...fixture.overrides,
      ...streamOverrides(settled: true),
      ...overrides,
    ],
    home: AdaptiveWorkspaceShell(
      location: Uri.parse('/chat/42'),
      child: Column(
        key: const ValueKey('routed-chat'),
        children: [
          ChatAppBar(onSearchPressed: () {}),
          const Expanded(child: SizedBox.expand()),
          if (composer) ChatInput(onSend: (_, _, {onAccepted}) => true),
        ],
      ),
    ),
  );
  return ProviderScope.containerOf(tester.element(_chat));
}

void _expectShown(WidgetTester tester) {
  expect(_collapse, findsOneWidget);
  expect(_expand, findsNothing);
  expect(tester.getSize(find.byType(ChatSidebar)).width, 320);
}

void _expectHidden(WidgetTester tester, {bool rtl = false}) {
  final l10n = AppLocalizations.of(tester.element(_chat))!;
  final expand = find.byTooltip(l10n.expandSidebar);
  expect(expand, findsOneWidget);
  expect(find.byTooltip(l10n.collapseSidebar), findsNothing);
  expect(find.byType(ChatSidebar), findsNothing);
  expect(find.byType(ChatSidebarRail), findsNothing);
  expect(tester.getTopLeft(_chat), Offset.zero);
  expect(tester.getSize(_chat).width, tester.view.physicalSize.width);
  final bar = find.byType(ChatAppBar);
  expect(find.descendant(of: bar, matching: expand), findsOneWidget);
  final model = find.byWidgetPredicate(
    (widget) =>
        widget is Semantics && widget.properties.label == l10n.chooseModel,
  );
  final expandRect = tester.getRect(expand);
  final modelRect = tester.getRect(model);
  expect(expandRect.size, const Size.square(AppLayout.hitTarget));
  expect(expandRect.center.dy, moreOrLessEquals(modelRect.center.dy));
  expect(
    rtl ? expandRect.left - modelRect.right : modelRect.left - expandRect.right,
    moreOrLessEquals(AppSpacing.xs),
  );
}
