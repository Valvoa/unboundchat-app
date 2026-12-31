// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/desktop/desktop_chat_shell.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/features/tasks/presentation/providers/tasks_screen_providers.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

enum _Screen { list, chat, welcome, settings }

// Measure after a fixed interval so an endless loop fails with frame counts.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 32; i++) {
    await tester.pump(const Duration(milliseconds: 250));
  }
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  // Drift releases its last stream subscriptions on a zero-duration timer.
  await tester.pump(Duration.zero);
}

Future<void> _mount(
  WidgetTester tester,
  _Screen screen,
  AppLayoutClass form,
) async {
  AppMotionFx.debugAmbientLoopsEnabled = true;
  await initTestPreferences(
    values: {'last_used_model_key': testModelGpt4o.uniqueKey},
  );
  final (:overrides, :db) = createTestOverrides();
  addTearDown(db.close);
  final chat = await insertTestConversation(
    db,
    modelId: testModelGpt4o.id,
    providerId: 'openrouter',
  );
  final messages = [
    await insertTestMessage(db, conversationId: chat.id, content: 'Question'),
    await insertTestMessage(
      db,
      conversationId: chat.id,
      content: 'Answer',
      role: MessageRole.assistant,
    ),
  ];
  final id = screen == _Screen.chat ? chat.id : null;
  final home = switch (screen) {
    _Screen.welcome => OnboardingScreen(onComplete: () {}),
    _Screen.settings =>
      form.isSplit ? const DesktopSettingsShell() : const SettingsScreen(),
    _Screen.list || _Screen.chat when form.isSplit => DesktopChatShell(
      location: Uri.parse(id == null ? '/' : '/chat/$id'),
      selectedConversationId: id,
      child: ChatScreen(conversationId: id, desktopEmbedded: true),
    ),
    _Screen.list => const ConversationsListScreen(),
    _Screen.chat => ChatScreen(conversationId: id),
  };
  PlatformUI.debugIsDesktopOverride = form.isSplit;
  AppLayoutClass.debugOverride = form;
  tester.view.physicalSize = form.isSplit
      ? const Size(1280, 720)
      : const Size(412, 892);
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    PlatformUI.debugIsDesktopOverride = null;
    AppLayoutClass.debugOverride = null;
  });
  await tester.pumpWidget(
    createTestApp(
      child: PixelFxHost(child: home),
      overrides: [
        ...overrides,
        conversationRepositoryProvider.overrideWithValue(
          ConversationRepositoryImpl(db),
        ),
        chatClockProvider.overrideWithValue(tester.binding.clock.now),
        ...streamOverrides(
          conversations: [chat],
          conversationsWithoutFolder: [chat],
          settled: true,
        ),
        messagesProvider(chat.id).overrideWith((_) => Stream.value(messages)),
        liveConversationProvider(
          chat.id,
        ).overrideWith((_) => Stream.value(chat)),
        syncEngineActivityProvider.overrideWithValue(const AsyncData(false)),
        openTasksProvider.overrideWithValue(const AsyncData([])),
        appVersionProvider.overrideWithValue(const AsyncData('1.5.0+1')),
      ],
    ),
  );
  await _settle(tester);
  if (screen == _Screen.chat) expect(find.text('Answer'), findsWidgets);
}

// Read the actual ticker providers, including retained and offstage widgets.
// Both Flutter ticker-provider mixins expose their tickers in debug builds.
List<Type> _tickingWidgets(WidgetTester tester) {
  final owners = <Type>[];
  for (final state in tester.allStates) {
    for (final property in state.toDiagnosticsNode().getProperties()) {
      final tickers = switch (property) {
        DiagnosticsProperty<Ticker>(value: final ticker?) => [ticker],
        DiagnosticsProperty<Set<Ticker>>(value: final tickers?) => tickers,
        _ => const <Ticker>[],
      };
      for (final ticker in tickers) {
        if (ticker.isTicking) owners.add(state.widget.runtimeType);
      }
    }
  }
  return owners;
}

// A post-frame observer also sees frames requested by timers during pump.
// Registering it does not itself schedule a frame.
Future<void> _measure(
  WidgetTester tester,
  String label, {
  bool minuteTick = false,
}) async {
  final binding = tester.binding;
  final owners = _tickingWidgets(tester);
  var frames = 0;
  var listening = true;
  void count(Duration _) {
    if (!listening) return;
    frames++;
    binding.addPostFrameCallback(count);
  }

  binding.addPostFrameCallback(count);
  final callbacks = <int>{};
  var scheduled = 0;
  // Keep the CI case short. --dart-define=IDLE_HZ=60 measures all 3600
  // vsync opportunities with the same 60-second fake clock.
  const hz = int.fromEnvironment('IDLE_HZ', defaultValue: 10);
  for (var i = 0; i < 60 * hz; i++) {
    callbacks.add(binding.transientCallbackCount);
    if (binding.hasScheduledFrame) scheduled++;
    await tester.pump(
      Duration(microseconds: ((i + 1) * 1000000 ~/ hz) - (i * 1000000 ~/ hz)),
    );
  }
  listening = false;
  debugPrint(
    '$label: frames=$frames scheduled=$scheduled callbacks=$callbacks owners=$owners',
  );
  expect(owners, isEmpty, reason: label);
  expect(callbacks, {0}, reason: label);
  expect(scheduled, 0, reason: label);
  expect(frames, minuteTick ? 1 : 0, reason: label);
}

void main() {
  for (final form in [AppLayoutClass.phone, AppLayoutClass.desktop]) {
    for (final screen in _Screen.values) {
      final label = '${form.name} ${screen.name}';
      testWidgets('$label comes to rest', (tester) async {
        await _mount(tester, screen, form);
        // A visible list/sidebar refreshes relative times once a minute.
        final minuteTick =
            screen == _Screen.list || (form.isSplit && screen == _Screen.chat);
        await _measure(tester, label, minuteTick: minuteTick);
        tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        await tester.pump();
        await _settle(tester);
        await _measure(tester, '$label reduced', minuteTick: minuteTick);
        await _unmount(tester);
      });
    }
  }

  testWidgets('hidden and covered desktop chats stop drawing and resume', (
    tester,
  ) async {
    await _mount(tester, _Screen.chat, AppLayoutClass.desktop);
    final binding = tester.binding;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    try {
      await tester.pump();
      expect(binding.hasScheduledFrame, isFalse);
      await tester.pump(const Duration(minutes: 1));
      expect(binding.hasScheduledFrame, isFalse);
      expect(_tickingWidgets(tester), isEmpty);
    } finally {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    await tester.pump();
    expect(binding.hasScheduledFrame, isTrue);
    final navigator = tester.state<NavigatorState>(
      find.byType(Navigator).first,
    );
    unawaited(
      navigator.push<void>(MaterialPageRoute(builder: (_) => const Scaffold())),
    );
    await tester.pumpAndSettle();
    await _measure(tester, 'desktop chat covered');
    navigator.pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 1);
    await _unmount(tester);
  });

  testWidgets('a cached offscreen corner needs no frames', (tester) async {
    AppMotionFx.debugAmbientLoopsEnabled = true;
    final scroll = ScrollController(initialScrollOffset: 160);
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: PixelFxHost(
          child: ListView(
            controller: scroll,
            children: const [
              OpenCornerBox(child: SizedBox(height: 100)),
              SizedBox(height: 1200),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(OpenCornerBox, skipOffstage: false), findsOneWidget);
    await _measure(tester, 'cached corner');
    scroll.jumpTo(0);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(tester.binding.transientCallbackCount, 1);
    await _unmount(tester);
  });

  testWidgets('a scrolled out settings corner stops until visible again', (
    tester,
  ) async {
    await _mount(tester, _Screen.settings, AppLayoutClass.phone);
    final scroll = Scrollable.of(
      tester.element(find.byType(OpenCornerBox).first),
    );
    scroll.position.jumpTo(300);
    await tester.pump();
    await _settle(tester);
    await _measure(tester, 'phone settings scrolled');
    scroll.position.jumpTo(0);
    await tester.pump();
    await _settle(tester);
    await _measure(tester, 'phone settings returned');
    await _unmount(tester);
  });
}
