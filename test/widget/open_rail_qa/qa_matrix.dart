// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_unread_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/lock_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_hero.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/shared/widgets/permission_request_card.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/features/tasks/presentation/providers/tasks_screen_providers.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/hi_res_text_contrast_guideline.dart';
import '../../helpers/open_rail_touch_target_guideline.dart';
import '../../helpers/design_golden_harness.dart' show loadDesignGoldenFonts;
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';

// Reduced visual matrix. Each of nine surfaces gets seven cases (63 PNGs).
// Form, theme, accent, locale and motion are varied; accent and locale are
// deliberately correlated here. The accessibility sweep below is Cartesian.
// Form        Theme  Accent  Locale  Scale  Motion
// phone       light  navy    en      1.0    reduced
// closed      dark   amber   ar      1.3    reduced
// open        light  cyan    hu      1.3    normal
// tablet-L    dark   navy    en      1.0    normal
// tablet-P    light  amber   ar      1.3    reduced
// desktop     dark   cyan    hu      1.3    reduced
// half        light  navy    en      1.0    normal
// Arabic labels use the bundled test fallback. Touch targets follow the
// AGENTS.md design rule of 44 logical pixels, not Material's 48 pixel default.

class _Case {
  const _Case(
    this.name,
    this.form,
    this.brightness,
    this.accent,
    this.locale,
    this.scale,
    this.reduced,
  );

  final String name;
  final OpenRailFormFactor form;
  final Brightness brightness;
  final Color accent;
  final Locale locale;
  final double scale;
  final bool reduced;

  TextDirection get direction =>
      locale.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr;
}

final _cases = <_Case>[
  const _Case(
    'phone_light_navy_en',
    OpenRailFormFactor.phone,
    Brightness.light,
    AccentPresets.defaultSeed,
    Locale('en'),
    1,
    true,
  ),
  _Case(
    'closed_dark_amber_ar',
    OpenRailFormFactor.foldableClosed,
    Brightness.dark,
    AccentPresets.all[5].color,
    const Locale('ar'),
    1.3,
    true,
  ),
  _Case(
    'open_light_cyan_hu',
    OpenRailFormFactor.foldable,
    Brightness.light,
    AccentPresets.all[6].color,
    const Locale('hu'),
    1.3,
    false,
  ),
  const _Case(
    'tablet_land_dark_navy_en',
    OpenRailFormFactor.tabletLandscape,
    Brightness.dark,
    AccentPresets.defaultSeed,
    Locale('en'),
    1,
    false,
  ),
  _Case(
    'tablet_port_light_amber_ar',
    OpenRailFormFactor.tablet,
    Brightness.light,
    AccentPresets.all[5].color,
    const Locale('ar'),
    1.3,
    true,
  ),
  _Case(
    'desktop_dark_cyan_hu',
    OpenRailFormFactor.desktop,
    Brightness.dark,
    AccentPresets.all[6].color,
    const Locale('hu'),
    1.3,
    true,
  ),
  const _Case(
    'half_light_navy_en',
    OpenRailFormFactor.desktopHalf,
    Brightness.light,
    AccentPresets.defaultSeed,
    Locale('en'),
    1,
    false,
  ),
];

/// The representative surfaces the QA matrix renders.
enum QaSurface {
  list,
  populatedChat,
  focusedComposer,
  settings,
  onboardingPage2,
  modelPicker,
  lock,
  approval,
  syncHero,
}

class _GoldenLockService extends AppLockService {
  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.pin),
    isResolved: true,
  );

  @override
  Future<int> getPinLength() async => 6;
}

// Representative catalog data. The QA matrix does not assert live inventory.
final _conversations = [
  for (var i = 0; i < 27; i++)
    buildTestConversation(
      id: i + 1,
      title: [
        'Is 1,000,003 a prime number?',
        'Find a flat in Split under €900 and draft the reply',
        'Q3 report: five plain bullets for the board',
        'Why does the sync pager skip the last page?',
        'When does the Split-Hvar catamaran leave?',
        'Hermes · home server',
      ][i % 6],
      isBookmarked: i == 1 || i == 3,
      updatedAt: DateTime(2026, 9, 28).subtract(Duration(hours: i)),
    ),
];

// Representative projects for the runtime-v2 list and sidebar.
final _projects = [
  buildTestProject(id: 1, name: 'Croatia trip — Split and Hvar'),
  buildTestProject(id: 2, name: 'Federated learning thesis notes'),
  buildTestProject(id: 3, name: 'Client website redesign and launch'),
];

// Representative catalog load, not a claim about live model availability.
final _models = <UnifiedModel>[
  testModelGpt4o,
  testModelClaude35,
  testModelGeminiFree,
  for (var i = 0; i < 29; i++)
    UnifiedModel(
      id: 'representative/model-$i',
      name: 'Representative multilingual reasoning model ${i + 1}',
      provider: ApiProviderType.openRouter,
      contextLength: 128000 + i * 4096,
      supportsReasoning: i.isEven,
      supportsVision: i % 3 == 0,
      supportsTools: true,
    ),
];

void _expectIconOnlyButtonsLabeled(WidgetTester tester) {
  for (final widget in tester.widgetList<Interactive>(
    find.byType(Interactive),
  )) {
    if (widget.onTap == null && widget.onTapAsync == null) continue;
    final root = find.byWidget(widget);
    final icons = find.descendant(of: root, matching: find.byType(Icon));
    final text = find.descendant(of: root, matching: find.byType(Text));
    if (icons.evaluate().isEmpty || text.evaluate().isNotEmpty) continue;
    final tooltip = find.ancestor(of: root, matching: find.byType(Tooltip));
    if (tooltip.evaluate().any(
      (element) =>
          (element.widget as Tooltip).message?.trim().isNotEmpty ?? false,
    )) {
      continue;
    }
    final semantics = find.ancestor(of: root, matching: find.byType(Semantics));
    if (semantics.evaluate().any(
      (element) =>
          (element.widget as Semantics).properties.label?.trim().isNotEmpty ??
          false,
    )) {
      continue;
    }
    expect(
      widget.semanticLabel?.trim(),
      isNotEmpty,
      reason:
          'Icon-only Interactive ${widget.style} key=${widget.key} '
          'icons=${tester.widgetList<Icon>(icons).map((icon) => icon.icon).toList()} '
          'has no semantic label.',
    );
  }
}

Widget _surface(
  QaSurface surface,
  OpenRailFormFactor form,
) => switch (surface) {
  QaSurface.list =>
    form.isDesktop
        ? Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: Row(
                children: [
                  SizedBox(
                    width: 304,
                    child: ChatSidebar(
                      selectedConversationId: 1,
                      filter: const SidebarAllChats(),
                      onSelectConversation: (_) {},
                      onNewChat: () {},
                      onOpenSearch: () {},
                      onOpenSettings: () {},
                      onOpenSyncSettings: () {},
                      onFilterChanged: (_) {},
                      onCollapse: () {},
                    ),
                  ),
                  const Expanded(child: SizedBox()),
                ],
              ),
            ),
          )
        : const ConversationsListScreen(),
  QaSurface.populatedChat => Builder(
    builder: (context) => Scaffold(
      backgroundColor: context.chroma.canvas,
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          MessageBubble(
            message: buildTestMessage(
              id: 9001,
              content: 'Why does the last page of sync results disappear?',
            ),
          ),
          MessageBubble(
            message: buildTestMessage(
              id: 9002,
              role: MessageRole.assistant,
              content:
                  'The cursor check runs before the final page is added. '
                  'Append the items first, then stop when the cursor is empty.',
            ),
          ),
        ],
      ),
    ),
  ),
  QaSurface.focusedComposer => Scaffold(
    body: Align(
      alignment: Alignment.bottomCenter,
      child: ChatInput(onSend: (_, attachments, {onAccepted}) => true),
    ),
  ),
  QaSurface.settings =>
    form.isDesktop ? const DesktopSettingsShell() : const SettingsScreen(),
  QaSurface.onboardingPage2 => OnboardingScreen(
    onComplete: () {},
    initialPage: 1,
  ),
  QaSurface.modelPicker => const ModelSelectionScreen(),
  QaSurface.lock => LockScreen(onUnlock: () {}),
  QaSurface.approval => Builder(
    builder: (context) => Scaffold(
      backgroundColor: context.chroma.canvas,
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: PermissionRequestCard(
              icon: AppIcons.shieldCheck,
              title: 'Allow the agent to open this address?',
              description: const Text(
                'The agent wants to read docs.example.test.',
              ),
              openRail: true,
              actions: [
                PermissionRequestAction(label: 'Allow', onPressed: () {}),
                PermissionRequestAction(label: 'Deny', onPressed: () {}),
              ],
            ),
          ),
        ),
      ),
    ),
  ),
  QaSurface.syncHero => Builder(
    builder: (context) => Scaffold(
      backgroundColor: context.chroma.canvas,
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: const SyncHero(enabled: true, busy: false, status: 'Ready'),
        ),
      ),
    ),
  ),
};

class _QaCaseOwner {
  AppDatabase? database;
}

Future<void> _pumpCase(
  WidgetTester tester, {
  required _QaCaseOwner owner,
  required QaSurface surface,
  required OpenRailFormFactor form,
  required Brightness brightness,
  required Color accent,
  required Locale locale,
  required double scale,
  required bool reduced,
}) async {
  await initTestPreferences();
  final (:overrides, :db) = createTestOverrides(models: _models);
  owner.database = db;
  AppMotionFx.debugAmbientLoopsEnabled = false;
  addTearDown(() => AppMotionFx.debugAmbientLoopsEnabled = true);
  await pumpOpenRailGolden(
    tester,
    home: _surface(surface, form),
    brightness: brightness,
    formFactor: form,
    accent: accent,
    locale: locale,
    textDirection: locale.languageCode == 'ar'
        ? TextDirection.rtl
        : TextDirection.ltr,
    textScale: scale,
    reduceMotion: reduced,
    overrides: [
      ...overrides,
      ...streamOverrides(
        conversations: _conversations,
        conversationsWithoutFolder: _conversations,
        bookmarkedConversations: _conversations
            .where((conversation) => conversation.isBookmarked)
            .toList(),
        projects: _projects,
        settled: true,
      ),
      chatNowProvider.overrideWithValue(DateTime(2026, 9, 28, 18)),
      // Page 2 is reviewed as shipped: release builds turn Guest admission on
      // (1.5.193), so a signed-out first run offers the agent path.
      if (surface == QaSurface.onboardingPage2) ...[
        guestAdmissionEnabledProvider.overrideWithValue(true),
        bootAdmissionKeyAvailableProvider.overrideWith((_) async => true),
      ],
      // The fixture shows never-read chats with an unread reply, as it did
      // when unread was derived from the row; rows now read the projection.
      unseenLocalConversationIdsProvider.overrideWithValue(
        AsyncData({
          for (final conversation in _conversations)
            if (conversation.lastReadAt == null) conversation.id,
        }),
      ),
      syncEngineActivityProvider.overrideWithValue(const AsyncData(false)),
      openTasksProvider.overrideWithValue(const AsyncData([])),
      runtimeComposerSkillsProvider.overrideWithValue(const AsyncData([])),
      appVersionProvider.overrideWithValue(const AsyncData('1.5.0+1')),
      appLockServiceProvider.overrideWith(_GoldenLockService.new),
      for (final id in [9001, 9002])
        messageAttachmentsProvider(
          id,
        ).overrideWithValue(const AsyncData(<Attachment>[])),
    ],
  );
  if (surface == QaSurface.settings && !reduced) {
    await tester.pump(const Duration(milliseconds: 1200));
  }
  if (surface == QaSurface.settings) {
    final context = tester.element(find.byType(Scaffold).first);
    final l10n = AppLocalizations.of(context)!;
    expect(find.text(l10n.signInToSubscribe), findsOneWidget);
    final subscription = find.widgetWithText(SettingsRow, l10n.subscription);
    expect(subscription, findsOneWidget);
    expect(
      find.descendant(
        of: subscription,
        matching: find.byType(CircularProgressIndicator),
      ),
      findsNothing,
    );
  }
  if (surface == QaSurface.onboardingPage2 && !reduced) {
    await tester.pump(const Duration(seconds: 4));
  }
  if (surface == QaSurface.focusedComposer) {
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    expect(
      tester
          .widget<TextField>(find.byType(TextField).first)
          .focusNode
          ?.hasFocus,
      isTrue,
    );
  }
}

/// Defines the golden cases and the full accessibility sweep for one surface.
///
/// Each surface lives in its own `qa_<surface>_test.dart` so the sharded runner
/// gives every surface its own process. One file with all ~3,000 cases grew a
/// single test isolate past 49 GB and stalled coverage collection in the gate.
void defineQaMatrix(QaSurface surface) {
  setUpAll(loadDesignGoldenFonts);
  void testCase(
    String name,
    Future<void> Function(WidgetTester, _QaCaseOwner) scenario,
  ) {
    testWidgets(name, (tester) async {
      final owner = _QaCaseOwner();
      try {
        await scenario(tester, owner);
      } finally {
        // Widget disposal cancels the actual query subscriptions. Pump their
        // zero-delay Drift retirement before closing this case's database and
        // before Flutter verifies that the widget test owns no pending timer.
        try {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(Duration.zero);
        } finally {
          await owner.database?.close();
          await tester.pump(Duration.zero);
        }
      }
    });
  }

  for (final visualCase in _cases) {
    testCase('golden ${surface.name} ${visualCase.name}', (
      tester,
      owner,
    ) async {
      await _pumpCase(
        tester,
        owner: owner,
        surface: surface,
        form: visualCase.form,
        brightness: visualCase.brightness,
        accent: visualCase.accent,
        locale: visualCase.locale,
        scale: visualCase.scale,
        reduced: visualCase.reduced,
      );
      expect(tester.takeException(), isNull);
      _expectIconOnlyButtonsLabeled(tester);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/${surface.name}_${visualCase.name}.png'),
      );
    });
  }

  // Every surface runs the full Cartesian accessibility sweep.
  for (final form in OpenRailFormFactor.values) {
    for (final brightness in Brightness.values) {
      for (final accent in <(String, Color)>[
        ('navy', AccentPresets.defaultSeed),
        ('amber', AccentPresets.all[5].color),
        ('cyan', AccentPresets.all[6].color),
      ]) {
        for (final locale in const [Locale('en'), Locale('ar'), Locale('hu')]) {
          for (final reduced in [false, true]) {
            testCase('a11y ${surface.name} ${form.name} '
                '${brightness.name} ${accent.$1} '
                '${locale.languageCode} reduced=$reduced', (
              tester,
              owner,
            ) async {
              await _pumpCase(
                tester,
                owner: owner,
                surface: surface,
                form: form,
                brightness: brightness,
                accent: accent.$2,
                locale: locale,
                scale: locale.languageCode == 'en' ? 1 : 1.3,
                reduced: reduced,
              );
              expect(tester.takeException(), isNull);
              _expectIconOnlyButtonsLabeled(tester);
              await expectLater(
                tester,
                meetsGuideline(labeledTapTargetGuideline),
              );
              if (!form.isDesktop) {
                await expectLater(
                  tester,
                  meetsGuideline(const OpenRailTouchTargetGuideline()),
                );
              }
              tester.view.physicalSize = form.logicalSize * 3;
              tester.view.devicePixelRatio = 3;
              await tester.pump();
              await expectLater(
                tester,
                meetsGuideline(const HiResTextContrastGuideline()),
              );
            });
          }
        }
      }
    }
  }
}
