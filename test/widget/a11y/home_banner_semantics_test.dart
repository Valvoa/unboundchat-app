// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_filter_row.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';
import 'package:unboundchat/shared/widgets/network_status_banner.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/list_stagger.dart';
import 'package:unboundchat/shared/widgets/sync_locked_banner.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'semantics_geometry.dart';

final _network = NotifierProvider<_Network, NetworkStatus>(_Network.new);

class _Network extends Notifier<NetworkStatus> {
  @override
  NetworkStatus build() => NetworkStatus.online;
  void change(NetworkStatus next) => state = next;
}

final _unlock = NotifierProvider<_Unlock, SyncUnlockState>(_Unlock.new);

class _Unlock extends Notifier<SyncUnlockState> {
  @override
  SyncUnlockState build() => const SyncUnlockState.ready();
  void change(SyncUnlockState next) => state = next;
}

/// What covers home while a banner changes. A pushed page puts home offstage;
/// a sheet keeps it painted but hides its semantics behind the barrier.
enum _Cover { page, sheet }

const _coverText = 'Representative covering route';
const _chatTitle = 'Representative conversation';

Finder _labelled(String label) => find.byWidgetPredicate(
  (widget) => widget is Semantics && widget.properties.label == label,
);

Finder _rowSemantics(Finder row) => find
    .descendant(
      of: row,
      matching: find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label != null,
      ),
    )
    .first;

class _Home {
  _Home(this.tester, this.cover);

  final WidgetTester tester;
  final _Cover cover;
  final l10n = AppLocalizationsEn();

  BuildContext get homeContext =>
      tester.element(find.byType(ConversationsListScreen, skipOffstage: false));
  BuildContext get coverContext => tester.element(find.text(_coverText));
  ProviderContainer get providers =>
      ProviderScope.containerOf(homeContext, listen: false);

  Future<void> pump() async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...overrides,
          networkStatusProvider.overrideWith((ref) => ref.watch(_network)),
          syncUnlockStateProvider.overrideWith((ref) => ref.watch(_unlock)),
          ...streamOverrides(
            settled: true,
            projects: [buildTestProject(id: 7, name: 'Representative work')],
            conversations: [
              for (var i = 0; i < 25; i++)
                buildTestConversation(id: i + 1, title: '$_chatTitle $i'),
            ],
          ),
        ],
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light,
          // ChatApp's host: the offline strip sits above the navigator.
          builder: (context, child) => NetworkAwareWidget(child: child!),
          home: const ConversationsListScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Every home control a banner can move: header, project rows, the first
  /// chat row and the footer.
  void check(String phase) {
    final rows = find.byWidgetPredicate(
      (widget) => widget is FilterRow || widget is ProjectFilterRow,
    );
    expect(rows, findsNWidgets(5));
    final probes = <String, Finder>{
      'New Chat': _labelled(l10n.newChat),
      'Search': _labelled(l10n.searchConversations),
      'logo': _labelled(l10n.appTitle),
      'Settings': _labelled(l10n.settings),
      'chat row': find
          .byWidgetPredicate(
            (widget) =>
                widget is Semantics &&
                (widget.properties.label?.startsWith(_chatTitle) ?? false),
          )
          .first,
      for (var i = 0; i < 5; i++) 'filter row $i': _rowSemantics(rows.at(i)),
      if (providers.read(_unlock).isUnlockRequired)
        'sync locked banner': _rowSemantics(
          find.byKey(const ValueKey('sync-locked-banner')),
        ),
    };
    for (final MapEntry(key: name, value: probe) in probes.entries) {
      expect(probe, findsOneWidget, reason: '$phase: $name');
      expectSemanticRectMatchesPaint(
        tester,
        tester.getSemantics(probe),
        probe,
        phase: '$phase: $name',
      );
    }
  }

  double get firstRowTop => tester
      .getRect(
        find
            .byWidgetPredicate(
              (widget) => widget is FilterRow || widget is ProjectFilterRow,
            )
            .first,
      )
      .top;

  Future<void> coverHome() async {
    const body = Center(child: Text(_coverText));
    switch (cover) {
      case _Cover.page:
        unawaited(
          Navigator.of(homeContext).push<void>(
            MaterialPageRoute(builder: (_) => const Scaffold(body: body)),
          ),
        );
      case _Cover.sheet:
        unawaited(
          showModalBottomSheet<void>(
            context: homeContext,
            builder: (_) => const SizedBox(height: 240, child: body),
          ),
        );
    }
    await tester.pumpAndSettle();
    expect(find.text(_coverText), findsOneWidget);
    expect(ModalRoute.of(homeContext)!.isCurrent, isFalse);
  }

  Future<void> uncoverHome() async {
    Navigator.of(coverContext).pop();
    await tester.pumpAndSettle();
    expect(find.text(_coverText), findsNothing);
    expect(ModalRoute.of(homeContext)!.isCurrent, isTrue);
  }

  Future<void> showError(BuildContext context, String message) async {
    AppFeedback.show(context, message: message, level: FeedbackLevel.error);
    await tester.pumpAndSettle();
    expect(find.byType(MaterialBanner), findsWidgets);
  }

  /// Taps Dismiss where it is reachable; behind a sheet's barrier only the
  /// notice's own close path is, which is what its Dismiss button calls.
  Future<void> dismissError({required bool covered}) async {
    if (covered && cover == _Cover.sheet) {
      ScaffoldMessenger.of(coverContext).removeCurrentMaterialBanner();
    } else {
      await tester.tap(find.text(l10n.dismiss));
    }
    await tester.pumpAndSettle();
    expect(find.byType(MaterialBanner, skipOffstage: false), findsNothing);
  }
}

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    // Keep row content still; the banner must be the only moving ancestor.
    FirstViewOnce('conversation-list').claim();
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    FirstViewOnce.clearForTesting();
  });

  for (final reduced in [false, true]) {
    for (final cover in _Cover.values) {
      final variant = '(cover=${cover.name}, reduced=$reduced)';

      Future<_Home> start(WidgetTester tester) async {
        if (reduced) {
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(disableAnimations: true);
          addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
          );
        }
        final home = _Home(tester, cover);
        await home.pump();
        home.check('home at rest');
        return home;
      }

      a11yTestWidgets(
        'N12 AppFeedback error banner changed while home is covered $variant',
        (tester) async {
          final home = await start(tester);
          final l10n = home.l10n;
          final restTop = home.firstRowTop;

          await home.showError(home.homeContext, l10n.fileSaveUnconfirmed);
          expect(home.firstRowTop, greaterThan(restTop));
          home.check('banner shown at home');

          // The 1.5.156 phone sequence: home last joined the semantics tree
          // with the banner, which then closed inside the covering route.
          await home.coverHome();
          await home.dismissError(covered: true);
          await home.uncoverHome();
          expect(home.firstRowTop, restTop);
          home.check('banner dismissed while covered');

          // Shown while a chat route is pushed, dismissed back at home.
          await home.coverHome();
          await home.showError(home.coverContext, l10n.fileSaveUnconfirmed);
          await home.uncoverHome();
          expect(home.firstRowTop, greaterThan(restTop));
          home.check('banner shown while covered');
          await home.dismissError(covered: false);
          expect(home.firstRowTop, restTop);
          home.check('banner dismissed at home');

          // A replacement of a different height, then an animated clear.
          await home.showError(home.homeContext, l10n.syncFailed('timeout'));
          final shortTop = home.firstRowTop;
          await home.coverHome();
          await home.showError(home.coverContext, l10n.fileSaveUnconfirmed);
          await home.uncoverHome();
          expect(home.firstRowTop, isNot(shortTop));
          home.check('banner replaced while covered');
          await home.coverHome();
          AppFeedback.clear(home.coverContext);
          await tester.pumpAndSettle();
          await home.uncoverHome();
          expect(home.firstRowTop, restTop);
          home.check('banner cleared while covered');
        },
      );

      a11yTestWidgets('N12 AppFeedback toasts while home is covered $variant', (
        tester,
      ) async {
        final home = await start(tester);
        final restTop = home.firstRowTop;
        AppFeedback.warning(home.homeContext, home.l10n.fileSaveUnconfirmed);
        await tester.pumpAndSettle();
        // Floating toasts overlay the route instead of resizing its body.
        expect(home.firstRowTop, restTop);
        home.check('toast shown at home');
        await home.coverHome();
        AppFeedback.info(home.coverContext, home.l10n.fileSaveUnconfirmed);
        await tester.pumpAndSettle();
        await home.uncoverHome();
        home.check('toast replaced while covered');
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), findsNothing);
        home.check('toast expired');
      });

      a11yTestWidgets(
        'N12 offline strip changed while home is covered $variant',
        (tester) async {
          final home = await start(tester);
          final network = home.providers.read(_network.notifier);
          final restTop = home.firstRowTop;

          await home.coverHome();
          network.change(NetworkStatus.offline);
          await tester.pumpAndSettle();
          await home.uncoverHome();
          expect(find.text(home.l10n.youreOffline), findsOneWidget);
          expect(home.firstRowTop, isNot(restTop));
          home.check('offline while covered');

          await home.coverHome();
          network.change(NetworkStatus.online);
          await tester.pumpAndSettle();
          await home.uncoverHome();
          expect(find.text(home.l10n.youreOffline), findsNothing);
          expect(home.firstRowTop, restTop);
          home.check('online while covered');
        },
      );

      a11yTestWidgets(
        'N12 sync locked banner changed while home is covered $variant',
        (tester) async {
          final home = await start(tester);
          final unlock = home.providers.read(_unlock.notifier);
          final restTop = home.firstRowTop;

          await home.coverHome();
          unlock.change(
            const SyncUnlockState.unlockRequired(
              SyncUnlockReason.keyMaterialAbsent,
            ),
          );
          await tester.pumpAndSettle();
          await home.uncoverHome();
          expect(find.byKey(const ValueKey('sync-locked-banner')), findsOne);
          expect(home.firstRowTop, greaterThan(restTop));
          home.check('sync locked while covered');

          await home.coverHome();
          unlock.change(const SyncUnlockState.ready());
          await tester.pumpAndSettle();
          await home.uncoverHome();
          expect(home.firstRowTop, restTop);
          home.check('sync unlocked while covered');
        },
      );
    }
  }
}
