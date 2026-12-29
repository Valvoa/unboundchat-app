// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/app_surface.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';

import '../../helpers/test_app.dart';

void main() {
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final desktop in [false, true]) {
    testWidgets('menu avoids every screen edge desktop=$desktop', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = desktop;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 412);
      tester.view.padding = const FakeViewPadding(
        left: 40,
        top: 24,
        right: 48,
        bottom: 32,
      );
      addTearDown(tester.view.reset);
      var anchor = Offset.zero;
      await _pumpLauncher(
        tester,
        onPressed: (context) => showAppMenu<String>(
          context: context,
          position: RelativeRect.fromLTRB(anchor.dx, anchor.dy, 0, 0),
          items: const [PopupMenuItem(value: 'one', child: Text('Action'))],
        ),
      );
      for (final corner in [
        Offset.zero,
        const Offset(800, 0),
        const Offset(0, 412),
        const Offset(800, 412),
      ]) {
        anchor = corner;
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        final bounds = tester.getRect(find.byType(AppSurface));
        expect(bounds.left, greaterThanOrEqualTo(40));
        expect(bounds.right, lessThanOrEqualTo(752));
        expect(bounds.top, greaterThanOrEqualTo(24));
        expect(bounds.bottom, lessThanOrEqualTo(380));
        await tester.tapAt(const Offset(400, 200));
        await tester.pumpAndSettle();
        expect(find.byType(AppSurface), findsNothing);
      }
    });
  }

  testWidgets('open menu moves when keyboard and screen size change', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 600);
    addTearDown(tester.view.reset);
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppMenu<String>(
        context: context,
        position: const RelativeRect.fromLTRB(700, 550, 0, 0),
        items: const [PopupMenuItem(value: 'one', child: Text('Action'))],
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 200);
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byType(AppSurface)).bottom,
      lessThanOrEqualTo(400),
    );
    tester.view.physicalSize = const Size(400, 500);
    await tester.pumpAndSettle();
    final bounds = tester.getRect(find.byType(AppSurface));
    expect(bounds.right, lessThanOrEqualTo(400));
    expect(bounds.bottom, lessThanOrEqualTo(300));
    expect(find.text('Action').hitTestable(), findsOneWidget);
  });

  testWidgets('menu stays above Android system navigation', (tester) async {
    PlatformUI.debugIsDesktopOverride = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 892);
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 48);
    addTearDown(tester.view.reset);

    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppMenu<String>(
        context: context,
        position: const RelativeRect.fromLTRB(300, 800, 301, 801),
        items: const [
          PopupMenuItem(value: 'bookmark', child: Text('Add bookmark')),
          PopupMenuItem(value: 'rename', child: Text('Rename')),
          PopupMenuItem(value: 'folder', child: Text('Move to folder')),
          PopupMenuItem(value: 'export', child: Text('Export')),
          PopupMenuItem(value: 'info', child: Text('Technical Info')),
          PopupMenuDivider(),
          PopupMenuItem(value: 'delete', child: Text('Delete')),
        ],
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(
      tester.getRect(find.byType(AppSurface)).bottom,
      lessThanOrEqualTo(844),
    );
    expect(find.text('Delete').hitTestable(), findsOneWidget);
  });

  testWidgets('tall menu scrolls to its last action above the keyboard', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 500);
    tester.view.padding = const FakeViewPadding(top: 24);
    tester.view.viewInsets = const FakeViewPadding(bottom: 200);
    addTearDown(tester.view.reset);
    Future<int?>? result;
    await _pumpLauncher(
      tester,
      onPressed: (context) {
        result = showAppMenu<int>(
          context: context,
          position: const RelativeRect.fromLTRB(300, 450, 301, 451),
          items: List.generate(
            20,
            (i) => PopupMenuItem(value: i, child: Text('Action $i')),
          ),
        );
      },
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final bounds = tester.getRect(find.byType(AppSurface));
    expect(bounds.top, greaterThanOrEqualTo(24));
    expect(bounds.bottom, lessThanOrEqualTo(300));
    await tester.scrollUntilVisible(
      find.text('Action 19'),
      100,
      scrollable: find.byType(Scrollable),
    );
    for (final opacity in tester.widgetList<Opacity>(
      find.ancestor(of: find.text('Action 19'), matching: find.byType(Opacity)),
    )) {
      expect(opacity.opacity, 1, reason: 'last menu entry must be visible');
    }
    await tester.tap(find.text('Action 19').hitTestable());
    await tester.pumpAndSettle();
    expect(await result, 19);
  });

  testWidgets('dialog transition owns one curve across rebuilds', (
    tester,
  ) async {
    late RawDialogRoute<void> route;
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppDialog<void>(
        context: context,
        onRouteCreated: (created) => route = created as RawDialogRoute<void>,
        builder: (_) => const Text('Dialog'),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final animation = _CountingAnimation();
    final replacement = _CountingAnimation();
    Future<void> rebuild(Animation<double> parent) => tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Builder(
          builder: (context) => route.buildTransitions(
            context,
            parent,
            const AlwaysStoppedAnimation(0),
            const SizedBox(),
          ),
        ),
      ),
    );
    await rebuild(animation);
    for (var i = 0; i < 20; i++) {
      await rebuild(animation);
    }
    expect(animation.statusListeners, 1);
    await rebuild(replacement);
    expect(animation.statusListeners, 0);
    expect(replacement.statusListeners, 1);
    await tester.pumpWidget(const SizedBox());
    expect(replacement.statusListeners, 0);
  });

  testWidgets('dialog provides Material styling and propagates its result', (
    tester,
  ) async {
    TextStyle? capturedStyle;
    Future<String?>? pendingResult;

    await _pumpLauncher(
      tester,
      onPressed: (context) {
        pendingResult = showAppDialog<String>(
          context: context,
          builder: (_) => Builder(
            builder: (dialogContext) {
              capturedStyle = DefaultTextStyle.of(dialogContext).style;
              return TextButton(
                onPressed: () => Navigator.pop(dialogContext, 'accepted'),
                child: const Text('Accept'),
              );
            },
          ),
        );
      },
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(capturedStyle, isNotNull);
    expect(capturedStyle!.decoration, isNot(TextDecoration.underline));
    expect(capturedStyle!.decorationStyle, isNot(TextDecorationStyle.double));
    expect(find.byType(OpenCornerBox), findsOneWidget);

    await tester.tap(find.text('Accept'));
    await tester.pumpAndSettle();
    expect(await pendingResult, 'accepted');
  });

  testWidgets('dialog respects dismissible and blocking barriers', (
    tester,
  ) async {
    Future<void>? pendingResult;
    var dismissible = false;

    await _pumpLauncher(
      tester,
      onPressed: (context) {
        pendingResult = showAppDialog<void>(
          context: context,
          barrierDismissible: dismissible,
          builder: (_) => const SizedBox(
            width: 220,
            height: 120,
            child: Center(child: Text('Protected body')),
          ),
        );
      },
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(find.text('Protected body'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await pendingResult;

    dismissible = true;
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(find.text('Protected body'), findsNothing);
    await pendingResult;
  });

  testWidgets('sheet uses a mobile bottom sheet and propagates its result', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    Future<String?>? pendingResult;
    await _pumpLauncher(
      tester,
      onPressed: (context) {
        pendingResult = showAppSheet<String>(
          context: context,
          builder: (sheetContext) => TextButton(
            onPressed: () => Navigator.pop(sheetContext, 'mobile'),
            child: const Text('Finish sheet'),
          ),
        );
      },
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.tap(find.text('Finish sheet'));
    await tester.pumpAndSettle();
    expect(await pendingResult, 'mobile');
  });

  testWidgets('app sheet adds one compact grab handle', (tester) async {
    PlatformUI.debugIsDesktopOverride = false;
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppSheet<void>(
        context: context,
        builder: (_) => const SizedBox(height: 120, child: Text('Sheet body')),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final handle = find.byWidgetPredicate(
      (widget) =>
          widget is SizedBox && widget.width == 36 && widget.height == 4,
    );
    expect(handle, findsOneWidget);
    final top = tester.getRect(find.byType(BottomSheet)).top;
    expect(
      tester.getRect(find.text('Sheet body')).top - top,
      lessThanOrEqualTo(24),
    );
  });

  testWidgets('dialog body gets the full frame width', (tester) async {
    PlatformUI.debugIsDesktopOverride = true;
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          content: Container(
            key: const ValueKey('dialog-content'),
            width: 340,
            height: 80,
            color: Colors.blue,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byKey(const ValueKey('dialog-content'))).width,
      340,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('short AlertDialog hugs its content on a phone', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppDialog<void>(
        context: context,
        builder: (_) =>
            const AlertDialog(title: Text('Title'), content: Text('Body')),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(OpenCornerBox)).height, lessThan(300));
  });

  testWidgets('short custom dialog hugs its content', (tester) async {
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppDialog<void>(
        context: context,
        builder: (_) =>
            const AppDialog(title: 'Title', body: Text('Body'), actions: []),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(OpenCornerBox)).height, lessThan(300));
  });

  for (final keyboardInset in [0.0, 240.0]) {
    testWidgets('custom dialog actions fit the frame inset=$keyboardInset', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      tester.view.padding = FakeViewPadding(
        top: 32,
        bottom: keyboardInset > 0 ? 0 : 24,
      );
      tester.view.viewInsets = FakeViewPadding(bottom: keyboardInset);
      addTearDown(tester.view.reset);
      MediaQueryData? dialogMedia;
      await _pumpLauncher(
        tester,
        onPressed: (context) => showAppDialog<void>(
          context: context,
          builder: (dialogContext) {
            dialogMedia = MediaQuery.of(dialogContext);
            return MediaQuery.withClampedTextScaling(
              minScaleFactor: 2,
              maxScaleFactor: 2,
              child: AppDialog(
                title: 'Security key',
                body: const SingleChildScrollView(
                  child: SizedBox(height: 2000, child: Text('Long content')),
                ),
                actions: [
                  AppDialogButton(
                    label: 'Close',
                    onPressed: () => Navigator.pop(dialogContext),
                  ),
                ],
              ),
            );
          },
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final frame = tester.getRect(find.byType(OpenCornerBox));
      final dialog = tester.getRect(find.byType(AppDialog));
      final action = tester.getRect(find.byType(AppDialogButton));
      expect(dialog.top, greaterThanOrEqualTo(frame.top));
      expect(dialog.bottom, lessThanOrEqualTo(frame.bottom));
      expect(action.top, greaterThanOrEqualTo(frame.top));
      expect(action.bottom, lessThanOrEqualTo(frame.bottom));
      final margin = keyboardInset > 0 ? 0 : AppLayout.dialogHeightInset / 2;
      final expectedHeight =
          844 - keyboardInset - 32 - (keyboardInset > 0 ? 0 : 24) - margin * 2;
      expect(frame.height, expectedHeight);
      expect(dialogMedia!.size.height, expectedHeight);
      expect(dialogMedia!.viewInsets, EdgeInsets.zero);
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -300),
      );
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(AppDialogButton)), action);
      await tester.tap(find.text('Close').hitTestable());
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsNothing);
    });
  }

  testWidgets('sheet border follows the rounded top corners', (tester) async {
    PlatformUI.debugIsDesktopOverride = false;
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppSheet<void>(
        context: context,
        builder: (_) => const SizedBox(height: 120, child: Text('Sheet')),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final shape = tester.widget<BottomSheet>(find.byType(BottomSheet)).shape;
    expect(shape, isA<RoundedRectangleBorder>());
    final border = shape! as RoundedRectangleBorder;
    expect(border.side.width, 1);
    expect(
      border.borderRadius,
      const BorderRadius.vertical(top: Radius.circular(AppRadius.xl)),
    );
  });

  testWidgets('sheet becomes a constrained overlay on desktop', (tester) async {
    PlatformUI.debugIsDesktopOverride = true;
    await _pumpLauncher(
      tester,
      onPressed: (context) {
        showAppSheet<void>(
          context: context,
          builder: (_) => const SizedBox(
            width: 900,
            height: 100,
            child: Text('Desktop sheet'),
          ),
        );
      },
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.byType(OpenCornerBox), findsOneWidget);
    expect(
      tester.getSize(find.byType(OpenCornerBox)).width,
      lessThanOrEqualTo(422),
    );
  });

  testWidgets('desktop sheet keeps window-relative height within its frame', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    const bodyKey = ValueKey('relative-sheet');
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (sheetContext) => SizedBox(
          key: bodyKey,
          height: MediaQuery.sizeOf(sheetContext).height * .6,
          child: const Text('Sheet'),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(bodyKey)).height, 480);

    tester.view.padding = const FakeViewPadding(top: 32);
    tester.view.viewInsets = const FakeViewPadding(bottom: 240);
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(bodyKey)).height, 336);

    // Safe areas can leave less room than the requested window fraction.
    tester.view.physicalSize = const Size(1280, 300);
    await tester.pumpAndSettle();
    final frame = tester.getRect(find.byType(OpenCornerBox));
    final body = tester.getRect(find.byKey(bodyKey));
    expect(frame.top, greaterThanOrEqualTo(32));
    expect(frame.bottom, lessThanOrEqualTo(60));
    expect(body.top, greaterThanOrEqualTo(frame.top));
    expect(body.bottom, lessThanOrEqualTo(frame.bottom));
    expect(tester.takeException(), isNull);
  });

  testWidgets('desktop sheet bounds a scrolling child by default', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 600);
    addTearDown(tester.view.reset);
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppSheet<void>(
        context: context,
        builder: (_) => ListView.builder(
          itemCount: 30,
          itemBuilder: (_, index) => ListTile(title: Text('Item $index')),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      tester.getSize(find.byType(OpenCornerBox)).height,
      lessThanOrEqualTo(552),
    );
    expect(find.text('Item 0'), findsOneWidget);
  });

  testWidgets('menu returns the selected value and closes on Escape', (
    tester,
  ) async {
    Future<String?>? pendingResult;
    await _pumpLauncher(
      tester,
      onPressed: (context) {
        pendingResult = showAppMenu<String>(
          context: context,
          position: const RelativeRect.fromLTRB(20, 20, 200, 200),
          items: const [
            PopupMenuItem<String>(value: 'one', child: Text('First item')),
          ],
        );
      },
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('First item'));
    await tester.pumpAndSettle();
    expect(await pendingResult, 'one');

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('First item'), findsNothing);
    expect(await pendingResult, isNull);
  });

  testWidgets('reduced motion presents a dialog on the first pump', (
    tester,
  ) async {
    ModalRoute<void>? reducedRoute;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: Builder(
              builder: (reducedContext) => ElevatedButton(
                onPressed: () => showAppDialog<void>(
                  context: reducedContext,
                  builder: (dialogContext) {
                    reducedRoute = ModalRoute.of(dialogContext);
                    return const Text('Immediate dialog');
                  },
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pump();
    expect(find.text('Immediate dialog'), findsOneWidget);
    expect(reducedRoute!.animation!.value, 1);
  });

  testWidgets('dialog uses the open corner and short exit timing', (
    tester,
  ) async {
    ModalRoute<void>? openedRoute;
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppDialog<void>(
        context: context,
        builder: (dialogContext) {
          openedRoute = ModalRoute.of(dialogContext);
          return const SizedBox(
            width: 220,
            height: 120,
            child: Center(child: Text('Dialog')),
          );
        },
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(OpenCornerBox), findsOneWidget);
    expect(openedRoute!.transitionDuration, AppMotion.med);
    expect(openedRoute!.reverseTransitionDuration, AppMotion.fast);
  });

  testWidgets('menu anchors to the start edge in RTL', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 500);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => showAppMenu<String>(
                    context: context,
                    position: const RelativeRect.fromLTRB(500, 100, 501, 101),
                    items: const [
                      PopupMenuItem(value: 'one', child: Text('Action')),
                    ],
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(AppSurface)).right, 500);
  });

  testWidgets('menu opens at a point anchor in LTR', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 500);
    addTearDown(tester.view.reset);
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppMenu<String>(
        context: context,
        position: const RelativeRect.fromLTRB(50, 100, 51, 101),
        items: const [PopupMenuItem(value: 'one', child: Text('Action'))],
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(AppSurface)).left, 50);
  });

  testWidgets('menu flips above a low anchor', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 500);
    addTearDown(tester.view.reset);
    await _pumpLauncher(
      tester,
      onPressed: (context) => showAppMenu<String>(
        context: context,
        position: const RelativeRect.fromLTRB(200, 450, 201, 451),
        items: const [PopupMenuItem(value: 'one', child: Text('Action'))],
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byType(AppSurface)).bottom,
      lessThanOrEqualTo(450),
    );
  });
}

Future<void> _pumpLauncher(
  WidgetTester tester, {
  required void Function(BuildContext context) onPressed,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: const [],
      child: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => onPressed(context),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ),
  );
}

class _CountingAnimation extends Animation<double> {
  int statusListeners = 0;

  @override
  double get value => .5;
  @override
  AnimationStatus get status => AnimationStatus.forward;
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
  @override
  void addStatusListener(AnimationStatusListener listener) => statusListeners++;
  @override
  void removeStatusListener(AnimationStatusListener listener) =>
      statusListeners--;
}
