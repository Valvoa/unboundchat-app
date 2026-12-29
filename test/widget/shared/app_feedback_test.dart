// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  const message = 'The sync conflict could not be resolved.';

  Widget testApp({
    Locale locale = const Locale('en'),
    String? actionLabel,
    VoidCallback? onAction,
    ThemeData? theme,
    double textScale = 1,
    bool reducedMotion = false,
  }) {
    return ProviderScope(
      child: MaterialApp(
        locale: locale,
        theme: theme ?? AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: reducedMotion,
          ),
          child: child!,
        ),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: _FeedbackHost(
          message: message,
          actionLabel: actionLabel,
          onAction: onAction,
        ),
      ),
    );
  }

  Widget testAppWithoutScaffoldMessenger() {
    return ProviderScope(
      child: WidgetsApp(
        color: Colors.white,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, _) => Theme(
          data: AppTheme.light,
          child: const _FeedbackHost(
            message: message,
            actionLabel: null,
            onAction: null,
          ),
        ),
      ),
    );
  }

  for (final locale in [
    const Locale('en'),
    const Locale('de'),
    const Locale('ar'),
  ]) {
    final labels = lookupAppLocalizations(locale);
    for (final theme in [AppTheme.light, AppTheme.dark]) {
      for (final width in [360.0, 412.0]) {
        for (final scale in [1.3, 2.0]) {
          testWidgets(
            'error actions stay inside border at $width / $scale / ${theme.brightness.name} / $locale',
            (tester) async {
              tester.view.devicePixelRatio = 1;
              tester.view.physicalSize = Size(width, 900);
              addTearDown(tester.view.reset);
              await tester.pumpWidget(
                testApp(
                  locale: locale,
                  theme: theme,
                  reducedMotion: theme.brightness == Brightness.dark,
                  textScale: scale,
                  actionLabel: labels.retry,
                  onAction: () {},
                ),
              );
              await tester.tap(find.text('Show error'));
              await tester.pumpAndSettle();
              final surface = find
                  .ancestor(
                    of: find.text(message),
                    matching: find.byWidgetPredicate(
                      (w) =>
                          w is Container &&
                          w.decoration is BoxDecoration &&
                          (w.decoration! as BoxDecoration).border != null,
                    ),
                  )
                  .first;
              final border = tester.getRect(surface);
              expect(
                MediaQuery.textScalerOf(
                  tester.element(find.text(message)),
                ).scale(14),
                closeTo(14 * scale, .01),
              );
              for (final label in [labels.retry, labels.dismiss]) {
                final button = find.widgetWithText(TextButton, label);
                final rect = tester.getRect(button);
                expect(border.contains(rect.topLeft), isTrue);
                expect(
                  border.contains(rect.bottomRight - const Offset(.01, .01)),
                  isTrue,
                );
                expect(rect.height, greaterThanOrEqualTo(44));
              }
              expect(tester.takeException(), isNull);
            },
          );
        }
      }
    }
  }

  testWidgets('dismisses after the widget that showed the banner is disposed', (
    tester,
  ) async {
    await tester.pumpWidget(testApp());
    await tester.tap(find.text('Show error'));
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsOneWidget);

    await tester.tap(find.text('Replace source'));
    await tester.pump();
    expect(find.text('Replacement content'), findsOneWidget);
    expect(find.byType(MaterialBanner), findsOneWidget);

    await tester.tap(find.text('Dismiss'));
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('dismisses while mounted and announces the persistent error', (
    tester,
  ) async {
    await tester.pumpWidget(testApp());
    await tester.tap(find.text('Show error'));
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.container == true &&
            widget.properties.liveRegion == true &&
            widget.properties.label == message,
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Dismiss'));
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('uses the localized dismiss label', (tester) async {
    const locale = Locale('de');
    final l10n = lookupAppLocalizations(locale);
    await tester.pumpWidget(testApp(locale: locale));
    await tester.tap(find.text('Show error'));
    await tester.pumpAndSettle();

    expect(find.text(l10n.dismiss), findsOneWidget);
    expect(find.text('Dismiss'), findsNothing);
  });

  testWidgets('custom action dismisses after the source is disposed', (
    tester,
  ) async {
    var actionCalls = 0;
    await tester.pumpWidget(
      testApp(actionLabel: 'Retry', onAction: () => actionCalls++),
    );
    await tester.tap(find.text('Show error'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Replace source'));
    await tester.pump();

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(actionCalls, 1);
    expect(find.byType(MaterialBanner), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('snack action closes its toast before showing the next', (
    tester,
  ) async {
    await tester.pumpWidget(testApp());
    final source = tester.element(find.text('Show error'));
    AppFeedback.show(
      source,
      message: 'Undo this',
      actionLabel: 'Undo',
      onAction: () => AppFeedback.show(source, message: 'Undone'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('Undo this'), findsNothing);
    expect(find.text('Undone'), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
  });

  for (final width in [360.0, 1280.0]) {
    testWidgets('short Undo action stays inline at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 780);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(testApp());
      var actionCalls = 0;
      AppFeedback.show(
        tester.element(find.text('Show error')),
        message: 'Chat deleted.',
        actionLabel: 'Undo',
        onAction: () => actionCalls++,
      );
      await tester.pumpAndSettle();

      final messageRect = tester.getRect(find.text('Chat deleted.'));
      final action = find.widgetWithText(TextButton, 'Undo');
      final actionRect = tester.getRect(action);
      expect(actionRect.center.dy, closeTo(messageRect.center.dy, 0.01));
      expect(actionRect.left, greaterThanOrEqualTo(messageRect.right));
      expect(tester.takeException(), isNull);

      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(actionCalls, 1);
      expect(find.byType(SnackBar), findsNothing);
    });
  }

  testWidgets('counts themed button width when choosing the action row', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      testApp(
        theme: AppTheme.light.copyWith(
          visualDensity: VisualDensity.standard,
          textButtonTheme: const TextButtonThemeData(
            style: ButtonStyle(
              minimumSize: WidgetStatePropertyAll(Size(120, 44)),
            ),
          ),
        ),
      ),
    );
    AppFeedback.show(
      tester.element(find.text('Show error')),
      message: 'Chat deleted.',
      actionLabel: 'Undo',
      onAction: () {},
    );
    await tester.pumpAndSettle();

    final messageRect = tester.getRect(find.text('Chat deleted.'));
    final actionRect = tester.getRect(find.widgetWithText(TextButton, 'Undo'));
    expect(actionRect.width, 120);
    expect(actionRect.top, greaterThanOrEqualTo(messageRect.bottom));
    expect(tester.takeException(), isNull);
  });

  for (final extraWidth in [0.0, 1.0]) {
    testWidgets('action at 25% plus $extraWidth uses the right row', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 780);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(testApp());
      await tester.tap(find.text('Toast normal'));
      await tester.pumpAndSettle();
      final availableWidth = tester
          .getSize(
            find.descendant(
              of: find.byKey(const ValueKey('app-feedback-toast')),
              matching: find.byType(LayoutBuilder),
            ),
          )
          .width;
      AppFeedback.clear(tester.element(find.text('Show error')));
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        testApp(
          theme: AppTheme.light.copyWith(
            visualDensity: VisualDensity.standard,
            textButtonTheme: TextButtonThemeData(
              style: ButtonStyle(
                fixedSize: WidgetStatePropertyAll(
                  Size(availableWidth * 0.25 + extraWidth, 44),
                ),
              ),
            ),
          ),
        ),
      );
      AppFeedback.show(
        tester.element(find.text('Show error')),
        message: 'Chat deleted.',
        actionLabel: 'Undo',
        onAction: () {},
      );
      await tester.pumpAndSettle();

      final messageRect = tester.getRect(find.text('Chat deleted.'));
      final actionRect = tester.getRect(
        find.widgetWithText(TextButton, 'Undo'),
      );
      if (extraWidth == 0) {
        expect(actionRect.center.dy, closeTo(messageRect.center.dy, 0.01));
      } else {
        expect(actionRect.top, greaterThanOrEqualTo(messageRect.bottom));
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('error and clear ignore contexts without a messenger', (
    tester,
  ) async {
    await tester.pumpWidget(testAppWithoutScaffoldMessenger());

    await tester.tap(find.text('Show error'));
    await tester.pump();
    final showException = tester.takeException();

    await tester.tap(find.text('Clear feedback'));
    await tester.pump();
    final clearException = tester.takeException();

    expect(showException, isNull);
    expect(clearException, isNull);
  });

  for (final locale in [const Locale('de'), const Locale('ar')]) {
    for (final theme in [AppTheme.light, AppTheme.dark]) {
      testWidgets(
        'warning action fits 2x text in $locale ${theme.brightness.name}',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(360, 780);
          addTearDown(tester.view.reset);
          final l10n = lookupAppLocalizations(locale);
          var actionCalls = 0;
          await tester.pumpWidget(
            testApp(locale: locale, theme: theme, textScale: 2),
          );
          AppFeedback.show(
            tester.element(find.text('Show error')),
            message: l10n.pendingIdentityApiKeyMoveFailed,
            level: FeedbackLevel.warning,
            actionLabel: l10n.openApiKeys,
            onAction: () => actionCalls++,
          );
          await tester.pumpAndSettle();

          final messageRect = tester.getRect(
            find.text(l10n.pendingIdentityApiKeyMoveFailed),
          );
          final action = find.widgetWithText(TextButton, l10n.openApiKeys);
          final actionRect = tester.getRect(action);
          final availableRect = tester.getRect(
            find.descendant(
              of: find.byKey(const ValueKey('app-feedback-toast')),
              matching: find.byType(LayoutBuilder),
            ),
          );
          expect(actionRect.top, greaterThanOrEqualTo(messageRect.bottom));
          if (locale.languageCode == 'ar') {
            expect(actionRect.left, closeTo(availableRect.left, 0.01));
          } else {
            expect(actionRect.right, closeTo(availableRect.right, 0.01));
          }
          expect(actionRect.height, greaterThanOrEqualTo(44));
          expect(actionRect.left, greaterThanOrEqualTo(16));
          expect(actionRect.right, lessThanOrEqualTo(344));
          expect(messageRect.top, greaterThanOrEqualTo(0));
          expect(actionRect.bottom, lessThanOrEqualTo(780));
          expect(tester.takeException(), isNull);

          await tester.tap(action);
          await tester.pumpAndSettle();
          expect(actionCalls, 1);
          expect(find.byType(SnackBar), findsNothing);
        },
      );
    }
  }

  testWidgets('toast clears the composer and sits lower elsewhere', (
    tester,
  ) async {
    await tester.pumpWidget(testApp());
    await tester.tap(find.text('Toast normal'));
    await tester.pump(const Duration(milliseconds: 400));
    final normalBottom = tester.getRect(find.text(message)).bottom;
    await tester.tap(find.text('Toast above composer'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      tester.getRect(find.text(message)).bottom,
      lessThan(normalBottom - 90),
    );
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });

  for (final width in [412.0, 1280.0]) {
    testWidgets('toast respects width at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(testApp());
      await tester.tap(find.text('Toast normal'));
      await tester.pump(const Duration(milliseconds: 400));
      final content = find.byKey(const ValueKey('app-feedback-toast'));
      final rect = tester.getRect(content);
      expect(rect.left, greaterThanOrEqualTo(16));
      expect(width - rect.right, greaterThanOrEqualTo(16));
      expect(rect.width, lessThanOrEqualTo(440));
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });
  }
}

class _FeedbackHost extends StatefulWidget {
  const _FeedbackHost({
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });

  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  State<_FeedbackHost> createState() => _FeedbackHostState();
}

class _FeedbackHostState extends State<_FeedbackHost> {
  var _showSource = true;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: _showSource
          ? _FeedbackSource(
              message: widget.message,
              actionLabel: widget.actionLabel,
              onAction: widget.onAction,
              onReplace: () => setState(() => _showSource = false),
            )
          : const Text('Replacement content'),
    );
  }
}

class _FeedbackSource extends StatelessWidget {
  const _FeedbackSource({
    required this.message,
    required this.actionLabel,
    required this.onAction,
    required this.onReplace,
  });

  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback onReplace;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        TextButton(
          onPressed: () => AppFeedback.error(
            context,
            message,
            actionLabel: actionLabel,
            onAction: onAction,
          ),
          child: const Text('Show error'),
        ),
        TextButton(onPressed: onReplace, child: const Text('Replace source')),
        TextButton(
          onPressed: () => AppFeedback.clear(context),
          child: const Text('Clear feedback'),
        ),
        TextButton(
          onPressed: () => AppFeedback.show(context, message: message),
          child: const Text('Toast normal'),
        ),
        TextButton(
          onPressed: () => AppFeedback.info(
            context,
            message,
            placement: ToastPlacement.aboveComposer,
          ),
          child: const Text('Toast above composer'),
        ),
      ],
    );
  }
}
