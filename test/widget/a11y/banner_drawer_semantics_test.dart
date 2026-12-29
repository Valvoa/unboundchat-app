// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_filter_row.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/list_stagger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'semantics_geometry.dart';

Finder _rowSemantics(Finder row) => find
    .descendant(
      of: row,
      matching: find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label != null,
      ),
    )
    .first;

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
    for (final clear in [false, true]) {
      for (final retainedRoute in [false, true]) {
        a11yTestWidgets('N5 real home rows track banner removal '
            '(reduced=$reduced, clear=$clear, retainedRoute=$retainedRoute)', (
          tester,
        ) async {
          tester.view.physicalSize = const Size(412, 915);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...overrides,
                ...streamOverrides(
                  settled: true,
                  projects: [
                    buildTestProject(
                      id: 7,
                      name: 'Representative work project',
                    ),
                  ],
                  conversations: [
                    for (var i = 0; i < 25; i++)
                      buildTestConversation(
                        id: i + 1,
                        title:
                            'Representative conversation $i with a long name',
                      ),
                  ],
                ),
              ],
              child: MediaQuery(
                data: MediaQueryData(
                  size: const Size(412, 915),
                  padding: const EdgeInsets.only(top: 24, bottom: 24),
                  disableAnimations: reduced,
                ),
                child: const ConversationsListScreen(),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final rows = find.byWidgetPredicate(
            (widget) => widget is FilterRow || widget is ProjectFilterRow,
          );
          expect(rows, findsNWidgets(5));
          final ids = [
            for (var i = 0; i < 5; i++)
              tester.getSemantics(_rowSemantics(rows.at(i))).id,
          ];
          final baseline = tester.getRect(rows.first);
          void check(String phase) {
            for (var i = 0; i < 5; i++) {
              final row = rows.at(i);
              final node = tester.getSemantics(_rowSemantics(row));
              // An offstage route leaves the tree; active rows must retain
              // their nodes throughout banner animation.
              if (!retainedRoute) {
                expect(node.id, ids[i], reason: 'Keep the original row node');
              }
              expectSemanticRectMatchesPaint(tester, node, row, phase: phase);
            }
          }

          check('before banner');
          final context = tester.element(find.byType(ConversationsListScreen));
          final homeState = tester.state(find.byType(ConversationsListScreen));
          final messenger = ScaffoldMessenger.of(context);
          // Exercise the real feedback banner rather than a different layout.
          AppFeedback.show(
            context,
            message: AppLocalizationsEn().syncFailed('Unknown error'),
            level: FeedbackLevel.error,
          );
          await tester.pumpAndSettle();
          expect(find.byType(MaterialBanner), findsOneWidget);
          expect(tester.getRect(rows.first).top, greaterThan(baseline.top));
          check('banner visible');
          final navigator = Navigator.of(context);
          if (retainedRoute) {
            // This reproduced N5: Flutter 3.44.5 retained the scroll parent's
            // banner-era rect/transform while its row geometry was correct.
            // PipelineOwner.flushSemantics clears a scroll boundary's own
            // geometry when tight constraints make it a relayout boundary.
            unawaited(
              navigator.push<void>(
                MaterialPageRoute(
                  builder: (_) => const Scaffold(
                    body: Center(child: Text('Representative chat route')),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(find.byType(ConversationsListScreen), findsNothing);
            expect(
              find.byType(ConversationsListScreen, skipOffstage: false),
              findsOneWidget,
            );
          }
          if (clear) {
            messenger.clearMaterialBanners();
          } else {
            messenger.hideCurrentMaterialBanner();
          }
          await tester.pump();
          for (var frame = 0; frame < 16; frame++) {
            await tester.pump(const Duration(milliseconds: 25));
            if (!retainedRoute) check('removing banner frame $frame');
          }
          await tester.pumpAndSettle();
          expect(find.byType(MaterialBanner), findsNothing);
          if (retainedRoute) {
            navigator.pop();
            await tester.pumpAndSettle();
            expect(
              tester.state(find.byType(ConversationsListScreen)),
              homeState,
            );
          }
          expect(tester.getRect(rows.first), baseline);
          check('banner gone, without selecting a row');
        });
      }
    }

    a11yTestWidgets(
      'N5 open Material Drawer keeps row bounds after banner (reduced=$reduced)',
      (tester) async {
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final scaffold = GlobalKey<ScaffoldState>();
        var builds = 0;
        final row = Builder(
          builder: (_) {
            builds++;
            return FilterRow(
              key: const ValueKey('retained-drawer-row'),
              icon: const Icon(Icons.folder_outlined),
              label: 'Representative project',
              count: 20,
              active: false,
              onTap: () {},
            );
          },
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: MediaQuery(
              data: MediaQueryData(disableAnimations: reduced),
              child: Scaffold(
                key: scaffold,
                appBar: AppBar(title: const Text('Representative home')),
                drawer: Drawer(
                  child: SafeArea(child: Column(children: [row])),
                ),
                body: const SizedBox.expand(),
              ),
            ),
          ),
        );
        scaffold.currentState!.openDrawer();
        await tester.pumpAndSettle();
        final painted = find.byKey(const ValueKey('retained-drawer-row'));
        final originalNode = tester.getSemantics(_rowSemantics(painted));
        final initialBuilds = builds;
        final context = scaffold.currentContext!;
        AppFeedback.show(
          context,
          message: AppLocalizationsEn().syncFailed('Unknown error'),
          level: FeedbackLevel.error,
        );
        await tester.pumpAndSettle();
        expect(find.byType(MaterialBanner), findsOneWidget);
        ScaffoldMessenger.of(context).clearMaterialBanners();
        await tester.pump();
        for (var frame = 0; frame < 16; frame++) {
          await tester.pump(const Duration(milliseconds: 25));
          final node = tester.getSemantics(_rowSemantics(painted));
          expect(node.id, originalNode.id);
          expectSemanticRectMatchesPaint(
            tester,
            node,
            painted,
            phase: 'open drawer, removing banner frame $frame',
          );
        }
        expect(builds, initialBuilds, reason: 'Do not repair by rebuilding');
        expect(scaffold.currentState!.isDrawerOpen, isTrue);
        expect(find.byType(MaterialBanner), findsNothing);
      },
    );
  }
}
