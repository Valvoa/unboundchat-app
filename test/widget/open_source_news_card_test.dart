// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/analytics/analytics_providers.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/update/update_info.dart';
import 'package:unboundchat/services/update/update_provider.dart';
import 'package:unboundchat/shared/providers/open_source_news_provider.dart';
import 'package:unboundchat/shared/utils/legal_document_launcher.dart';
import 'package:unboundchat/shared/widgets/open_source_news_card.dart';
import 'package:unboundchat/shared/widgets/sync_locked_banner.dart';
import 'package:unboundchat/shared/widgets/upgrade_nudge_banner.dart';

import '../helpers/deployment_fixtures.dart';
import '../helpers/test_app.dart';
import '../helpers/test_data_builders.dart';
import '../helpers/test_provider_overrides.dart';

const _updated = <String, Object>{'onboarding_completed': true};
const _repository = 'https://github.com/Valvoa/unboundchat-app';

class _Browser extends UrlLauncherPlatform {
  bool opens = true;
  Completer<bool>? pending;
  final urls = <String>[];
  @override
  Null get linkDelegate => null;
  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    expect(options.mode, PreferredLaunchMode.externalApplication);
    urls.add(url);
    return pending?.future ?? opens;
  }
}

class _Preferences extends Fake implements SharedPreferences {
  final news = Completer<bool>();
  bool completed = false;

  @override
  Future<bool> setBool(String key, bool value) async {
    if (key == OpenSourceNews.seenKey) return news.future;
    completed = key == 'onboarding_completed' && value;
    return true;
  }
}

const _offer = UpdateState(
  lastResult: UpdateCheckResult(
    updateAvailable: true,
    currentVersion: '1.5.256',
    currentBuildNumber: 1,
  ),
);

final _syncLocked = NotifierProvider<_SyncLocked, bool>(_SyncLocked.new);

class _SyncLocked extends Notifier<bool> {
  @override
  bool build() => true;
  void unlock() => state = false;
}

void main() {
  final l10n = AppLocalizationsEn();
  final card = find.byType(OpenSourceNewsCard);
  // It takes no room in tests, so the finder must not skip it.
  final reminder = find.byType(UpgradeNudgeBanner, skipOffstage: false);
  late UrlLauncherPlatform previous;
  late _Browser browser;
  late List<String> logs;

  setUp(() {
    previous = UrlLauncherPlatform.instance;
    UrlLauncherPlatform.instance = browser = _Browser();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    UrlLauncherPlatform.instance = previous;
    AppLogger.instance.clearSessionSink();
    PlatformUI.debugIsDesktopOverride = null;
  });

  Future<List<Object?>> captureRemote(WidgetTester tester) async {
    final events = <Object?>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (_, row) async {
        events.add(row['p_event']);
        return 'recorded';
      },
    );
    addTearDown(analytics.dispose);
    await tester.runAsync(() async {
      await analytics.setEnabled(true);
      await analytics.initialize();
    });
    expect(analytics.isEnabled, isTrue);
    AppLogger.instance.installRemoteSink(analytics);
    addTearDown(AppLogger.instance.clearRemoteSink);
    return events;
  }

  /// Ends the app; the database streams close one timer tick later.
  Future<void> stop(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  }

  /// One start of the app: a new provider scope over the saved preferences.
  Future<void> start(
    WidgetTester tester, {
    bool desktop = false,
    bool syncLocked = false,
    Size size = const Size(412, 892),
    double textScale = 1,
    AnalyticsService? analytics,
  }) async {
    PlatformUI.debugIsDesktopOverride = desktop;
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await stop(tester);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(
            settled: true,
            conversations: [
              for (var i = 0; i < 25; i++)
                buildTestConversation(id: i + 1, title: 'Conversation $i'),
            ],
          ),
          if (syncLocked)
            syncUnlockStateProvider.overrideWith(
              (ref) => ref.watch(_syncLocked)
                  ? const SyncUnlockState.unlockRequired(
                      SyncUnlockReason.keyMaterialAbsent,
                    )
                  : const SyncUnlockState.ready(),
            ),
          if (analytics != null)
            analyticsServiceProvider.overrideWithValue(analytics),
        ],
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: true,
              textScaler: TextScaler.linear(textScale),
            ),
            child: desktop
                ? Scaffold(
                    body: Row(
                      children: [
                        SizedBox(
                          width: 280,
                          child: ChatSidebar(
                            selectedConversationId: null,
                            filter: const SidebarAllChats(),
                            onSelectConversation: (_) {},
                            onNewChat: () {},
                            onOpenSearch: () {},
                            onOpenSettings: () {},
                            onOpenSyncSettings: () {},
                            onFilterChanged: (_) {},
                          ),
                        ),
                        const Expanded(child: SizedBox()),
                      ],
                    ),
                  )
                : const ConversationsListScreen(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  ProviderContainer scope(WidgetTester tester) => ProviderScope.containerOf(
    tester.element(
      find.byWidgetPredicate(
        (widget) => widget is ConversationsListScreen || widget is ChatSidebar,
      ),
    ),
    listen: false,
  );

  for (final desktop in [false, true]) {
    final place = desktop ? 'sidebar' : 'chat list';

    testWidgets('$place: Close ends the news for good', (tester) async {
      await initTestPreferences(values: _updated);
      await start(tester, desktop: desktop);
      expect(card, findsOneWidget);
      expect(reminder, findsNothing);

      await tester.tap(find.bySemanticsLabel(l10n.close));
      await tester.pumpAndSettle();
      expect(card, findsNothing);
      expect(reminder, findsNothing, reason: 'nothing else takes its place');
      expect(browser.urls, isEmpty);
      expect(logs.join(), isNot(contains('open_source')));

      await start(tester, desktop: desktop);
      expect(card, findsNothing);
      expect(reminder, findsOneWidget);
      await stop(tester);
    });

    testWidgets('$place: an ignored card is still there after a restart', (
      tester,
    ) async {
      await initTestPreferences(values: _updated);
      await start(tester, desktop: desktop);
      await start(tester, desktop: desktop);
      expect(card, findsOneWidget);
      await stop(tester);
    });

    testWidgets('$place: an update offer comes first, the news next time', (
      tester,
    ) async {
      await initTestPreferences(values: _updated);
      await start(tester, desktop: desktop);
      expect(card, findsOneWidget);
      scope(tester).read(updateNotifierProvider.notifier).state = _offer;
      await tester.pumpAndSettle();
      expect(card, findsNothing);

      await start(tester, desktop: desktop);
      expect(card, findsOneWidget);
      await stop(tester);
    });

    testWidgets('$place: a locked sync goes first', (tester) async {
      await initTestPreferences(values: _updated);
      await start(tester, desktop: desktop, syncLocked: true);
      expect(find.byType(SyncLockedBanner), findsOneWidget);
      expect(card, findsNothing);
      scope(tester).read(_syncLocked.notifier).unlock();
      await tester.pumpAndSettle();
      expect(find.byType(SyncLockedBanner), findsNothing);
      expect(card, findsNothing, reason: 'it waits for another start');

      await start(tester, desktop: desktop);
      expect(card, findsOneWidget);
      await stop(tester);
    });
  }

  testWidgets('the question about reports comes first', (tester) async {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
    Future<AnalyticsService> launch() async {
      final analytics = AnalyticsService(
        emitRemotely: false,
        authBootstrap: () async => null,
      );
      addTearDown(analytics.dispose);
      await analytics.bootstrapAuth();
      return analytics;
    }

    await initTestPreferences(values: _updated);
    final unanswered = await launch();
    expect(unanswered.telemetryChoice, TelemetryChoiceState.unanswered);
    await start(tester, analytics: unanswered);
    expect(card, findsNothing);

    await initTestPreferences(
      values: {..._updated, 'analytics_enabled': false},
    );
    final answered = await launch();
    expect(answered.telemetryChoice, TelemetryChoiceState.answered);
    await start(tester, analytics: answered);
    expect(card, findsOneWidget);
    await stop(tester);
  });

  testWidgets('closed stays closed after an account is removed here', (
    tester,
  ) async {
    await initTestPreferences(values: _updated);
    await start(tester);
    await tester.tap(find.bySemanticsLabel(l10n.close));
    await tester.pumpAndSettle();
    await eraseLocalDataAccountPreferences(
      LocalDataIdentity.authenticated('removed-account'),
    );
    await start(tester);
    expect(card, findsNothing);
    await stop(tester);
  });

  testWidgets('About keeps a way to the code', (tester) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          analyticsEnabledProvider.overrideWithBuild((ref, notifier) => false),
          appVersionProvider.overrideWith((_) async => '1.5.256+1'),
        ],
        child: const Scaffold(
          body: SingleChildScrollView(child: AboutSection()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.sourceCode));
    await tester.pump();
    expect(browser.urls, [_repository]);
  });

  testWidgets('both links open; the card stays until the next start', (
    tester,
  ) async {
    await initTestPreferences(values: _updated);
    await start(tester);
    await tester.tap(find.text(l10n.openSourceNewsCode));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.openSourceNewsHelp));
    await tester.pumpAndSettle();
    expect(browser.urls, [
      _repository,
      '$_repository/blob/HEAD/CONTRIBUTING.md',
    ]);
    expect(card, findsOneWidget);

    await start(tester);
    expect(card, findsNothing);
    await stop(tester);
  });

  for (final accepted in [true, false]) {
    testWidgets('sidebar removed before browser responds ($accepted)', (
      tester,
    ) async {
      await initTestPreferences(values: _updated);
      await start(tester, desktop: true, size: const Size(1100, 900));
      final response = browser.pending = Completer<bool>();
      await tester.tap(find.text(l10n.openSourceNewsHelp));
      expect(browser.urls, hasLength(1));
      await stop(tester);
      response.complete(accepted);
      await tester.pump();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(OpenSourceNews.seenKey) ?? false, accepted);
    });
  }

  testWidgets(
    'onboarding completes while news is pending and survives refusal',
    (tester) async {
      await initTestPreferences();
      final events = await captureRemote(tester);
      final prefs = _Preferences();
      final container = ProviderContainer(
        overrides: [
          onboardingPreferencesLoaderProvider.overrideWithValue(
            () async => prefs,
          ),
        ],
      );
      addTearDown(container.dispose);
      final completion = container
          .read(onboardingNotifierProvider.notifier)
          .completeOnboarding();
      await tester.pump();
      expect(prefs.completed, isTrue);
      expect(container.read(onboardingNotifierProvider), isTrue);
      prefs.news.complete(false);
      await completion;
      await tester.pump();
      expect(logs, contains(contains('operation=open_source_news_seen')));
      expect(events, isNot(contains('ui.guarded_action.failed')));
    },
  );

  testWidgets('without a browser it offers the address and stays unseen', (
    tester,
  ) async {
    await initTestPreferences(values: _updated);
    browser.opens = false;
    await start(tester);
    final events = await captureRemote(tester);
    await tester.tap(find.text(l10n.openSourceNewsCode));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.text(l10n.legalDocumentBrowserUnavailable(_repository)),
      findsOneWidget,
    );
    expect(find.text(l10n.copy), findsOneWidget);
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.guarded_action.failed'),
          contains('document=source_code'),
          contains('reason=browser_unavailable'),
        ),
      ),
    );
    expect(logs.join('\n'), isNot(contains(_repository)));
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        throw PlatformException(code: 'refused');
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.text(l10n.copy));
    await tester.pump();
    expect(logs, contains(contains('phase=copy_link')));
    expect(events, isNot(contains('ui.guarded_action.failed')));

    await start(tester);
    expect(card, findsOneWidget);
    await openLegalDocument(tester.element(card), LegalDocument.terms);
    await tester.pump();
    expect(events, contains('ui.guarded_action.failed'));
    await stop(tester);
  });

  testWidgets('a person who finishes onboarding here never gets the news', (
    tester,
  ) async {
    await initTestPreferences();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container
        .read(onboardingNotifierProvider.notifier)
        .completeOnboarding();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('onboarding_completed'), isTrue);

    await start(tester);
    expect(card, findsNothing);
    await stop(tester);
  });

  test('an unreadable answer hides the news and is reported', () async {
    SharedPreferences.setMockInitialValues({
      ..._updated,
      OpenSourceNews.seenKey: 'not a bool',
    });
    final container = ProviderContainer(
      overrides: [
        syncUnlockStateProvider.overrideWithValue(
          const SyncUnlockState.ready(),
        ),
      ],
    );
    addTearDown(container.dispose);
    expect(
      await container.read(openSourceNewsProvider.future),
      OpenSourceNewsCardState.absent,
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.render_section.degraded'),
          contains('entityKind=open_source_news'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
  });

  for (final desktop in [false, true]) {
    testWidgets('screen reader and Tab: text, links, Close, then the '
        '${desktop ? 'sidebar' : 'list'}', (tester) async {
      final semantics = tester.ensureSemantics();
      await initTestPreferences(values: _updated);
      await start(tester, desktop: desktop);
      final code = '${l10n.openSourceNewsCode}. ${l10n.opensInBrowser}';
      final help = '${l10n.openSourceNewsHelp}. ${l10n.opensInBrowser}';
      final read = tester.semantics
          .simulatedAccessibilityTraversal()
          .map((node) => node.label)
          .toList();
      final first = read.indexOf(l10n.openSourceNewsTitle);
      expect(first, isNonNegative);
      expect(read.sublist(first, first + 5), [
        l10n.openSourceNewsTitle,
        l10n.openSourceNewsBody,
        code,
        help,
        l10n.close,
      ]);

      bool focused(String label) =>
          tester
              .getSemantics(find.bySemanticsLabel(label))
              .flagsCollection
              .isFocused ==
          Tristate.isTrue;
      for (var i = 0; i < 12 && !focused(code); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      expect(focused(code), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(focused(help), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(focused(l10n.close), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(card, findsNothing);
      expect(
        FocusManager.instance.primaryFocus,
        isNot(isA<FocusScopeNode>()),
        reason: 'the keyboard goes on with the next control',
      );
      semantics.dispose();
      await stop(tester);
    });
  }

  for (final (name, desktop, size) in [
    ('320 dp phone', false, const Size(320, 640)),
    ('sidebar', true, const Size(900, 600)),
  ]) {
    testWidgets('$name at text scale 2: whole text, 44 px targets', (
      tester,
    ) async {
      await initTestPreferences(values: _updated);
      await start(tester, desktop: desktop, size: size, textScale: 2);
      expect(tester.takeException(), isNull);
      for (final text in [
        l10n.openSourceNewsTitle,
        l10n.openSourceNewsBody,
        l10n.openSourceNewsCode,
        l10n.openSourceNewsHelp,
      ]) {
        final paragraph = tester.renderObject<RenderParagraph>(
          find.descendant(of: find.text(text), matching: find.byType(RichText)),
        );
        expect(paragraph.didExceedMaxLines, isFalse, reason: text);
        expect(
          paragraph.size.height,
          greaterThanOrEqualTo(
            paragraph.getMaxIntrinsicHeight(paragraph.size.width),
          ),
          reason: text,
        );
      }
      for (final label in [
        '${l10n.openSourceNewsCode}. ${l10n.opensInBrowser}',
        '${l10n.openSourceNewsHelp}. ${l10n.opensInBrowser}',
        l10n.close,
      ]) {
        final target = tester.getSize(find.bySemanticsLabel(label));
        expect(target.height, greaterThanOrEqualTo(44), reason: label);
        expect(target.width, greaterThanOrEqualTo(44), reason: label);
      }
      await tester.scrollUntilVisible(
        find.text('Conversation 0'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(tester.takeException(), isNull);
      await stop(tester);
    });
  }
}
