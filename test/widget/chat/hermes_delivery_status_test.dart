// SPDX-License-Identifier: MIT
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_delivery_status.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

const _enabledButtonStates = <Set<WidgetState>>[
  {},
  {WidgetState.focused},
  {WidgetState.hovered},
  {WidgetState.pressed},
];

final class _TextButtonStyleProbe extends TextButton {
  const _TextButtonStyleProbe()
    : super(onPressed: null, child: const SizedBox.shrink());

  ButtonStyle inspectDefaultStyle(BuildContext context) =>
      super.defaultStyleOf(context);

  ButtonStyle? inspectThemeStyle(BuildContext context) =>
      super.themeStyleOf(context);
}

Color? _resolveButtonColor(
  ButtonStyleButton button,
  BuildContext context,
  Set<WidgetState> states,
  WidgetStateProperty<Color?>? Function(ButtonStyle style) property,
) {
  final widgetStyle = button.style;
  const probe = _TextButtonStyleProbe();
  final themeStyle = probe.inspectThemeStyle(context);
  final defaultStyle = probe.inspectDefaultStyle(context);
  return switch (widgetStyle == null
      ? null
      : property(widgetStyle)?.resolve(states)) {
    final color? => color,
    null => switch (themeStyle == null
        ? null
        : property(themeStyle)?.resolve(states)) {
      final color? => color,
      null => property(defaultStyle)?.resolve(states),
    },
  };
}

void _expectButtonContrast({
  required ButtonStyleButton button,
  required BuildContext context,
  required Color surface,
  required String description,
}) {
  final failures = <String>[];
  for (final states in _enabledButtonStates) {
    final backgroundPaint =
        _resolveButtonColor(
          button,
          context,
          states,
          (style) => style.backgroundColor,
        ) ??
        Colors.transparent;
    final background = Color.alphaBlend(backgroundPaint, surface);
    final overlay =
        _resolveButtonColor(
          button,
          context,
          states,
          (style) => style.overlayColor,
        ) ??
        Colors.transparent;
    final paintedBackground = Color.alphaBlend(overlay, background);
    final foreground = _resolveButtonColor(
      button,
      context,
      states,
      (style) => style.foregroundColor,
    );
    if (foreground == null) {
      throw StateError('Enabled button has no resolved foreground color');
    }
    final paintedForeground = Color.alphaBlend(foreground, paintedBackground);
    final contrast = AppChroma.contrastRatio(
      paintedForeground,
      paintedBackground,
    );
    if (contrast < 4.5) {
      failures.add(
        '$states $contrast ${paintedForeground.toARGB32()} '
        'on ${paintedBackground.toARGB32()}',
      );
    }
  }
  expect(failures, isEmpty, reason: '$description: ${failures.join('; ')}');
}

List<String> _semanticsLabels(WidgetTester tester) {
  final labels = <String>[];

  void visit(SemanticsNode node) {
    if (node.isMergedIntoParent) return;
    final label = node.getSemanticsData().label;
    if (label.isNotEmpty) labels.add(label);
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  for (final view in tester.binding.renderViews) {
    visit(view.owner!.semanticsOwner!.rootSemanticsNode!);
  }
  return labels;
}

int _labelOccurrences(List<String> labels, String value) =>
    labels.fold(0, (total, label) => total + value.allMatches(label).length);

void main() {
  Widget app({
    required HermesMessageDelivery delivery,
    required ThemeData theme,
    required Size size,
    required double textScale,
    Locale locale = const Locale('de'),
    HermesDeliveryPlacement placement = HermesDeliveryPlacement.transcript,
    ValueChanged<int>? onDiscard,
    ValueChanged<int>? onRetry,
    ValueChanged<int>? onCancel,
    ValueChanged<int>? onSendAgain,
  }) => MaterialApp(
    locale: locale,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: theme,
    home: MediaQuery(
      data: MediaQueryData(
        size: size,
        textScaler: TextScaler.linear(textScale),
        disableAnimations: true,
      ),
      child: Scaffold(
        body: Builder(
          builder: (context) => ColoredBox(
            color: Theme.of(context).colorScheme.primaryContainer,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: size.width,
                child: HermesDeliveryStatus(
                  delivery: delivery,
                  placement: placement,
                  onDiscard: onDiscard,
                  onRetry: onRetry,
                  onCancel: onCancel,
                  onSendAgain: onSendAgain,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  for (final locale in [const Locale('en'), const Locale('ar')]) {
    testWidgets(
      'review row aligns to the trailing edge in ${locale.languageCode}',
      (tester) async {
        await tester.pumpWidget(
          app(
            delivery: const HermesMessageDelivery(
              localMessageId: 1,
              status: HermesMessageDeliveryStatus.needsReview,
              canRetry: false,
              canCancel: true,
            ),
            theme: AppTheme.light,
            size: const Size(800, 600),
            textScale: 1,
            locale: locale,
            onCancel: (_) {},
            onSendAgain: (_) {},
          ),
        );
        await tester.pumpAndSettle();
        final row = find
            .descendant(
              of: find.byType(HermesDeliveryStatus),
              matching: find.byType(Wrap),
            )
            .first;
        final send = find.byKey(const ValueKey('hermes-send-again-1'));
        final rtl = locale.languageCode == 'ar';
        expect(
          rtl ? tester.getTopLeft(send).dx : tester.getTopRight(send).dx,
          rtl ? tester.getTopLeft(row).dx : tester.getTopRight(row).dx,
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('hermes-delivery-detail-1')),
              )
              .textAlign,
          TextAlign.end,
        );
      },
    );
  }

  for (final locale in [const Locale('en'), const Locale('ar')]) {
    final rtl = locale.languageCode == 'ar';

    testWidgets('composer delivery starts each run in ${locale.languageCode}', (
      tester,
    ) async {
      await tester.pumpWidget(
        app(
          delivery: const HermesMessageDelivery(
            localMessageId: 1,
            status: HermesMessageDeliveryStatus.notSent,
            canRetry: true,
            canCancel: false,
            reasonCode: HermesOutboxReasonCode.mailboxFull,
          ),
          placement: HermesDeliveryPlacement.composer,
          theme: AppTheme.light,
          size: const Size(320, 640),
          textScale: 2,
          locale: locale,
          onRetry: (_) {},
        ),
      );
      final row = find.byType(HermesDeliveryStatus);
      final label = find.byKey(const ValueKey('hermes-delivery-1'));
      final detail = find.byKey(const ValueKey('hermes-delivery-detail-1'));
      final retry = find.byKey(const ValueKey('hermes-retry-1'));
      double start(Finder finder) =>
          rtl ? tester.getTopRight(finder).dx : tester.getTopLeft(finder).dx;
      expect(
        tester.getTopLeft(retry).dy,
        greaterThan(tester.getTopLeft(label).dy),
      );
      for (final firstInRun in [label, detail, retry]) {
        expect(start(firstInRun), start(row));
      }
      expect(tester.widget<Text>(detail).textAlign, TextAlign.start);
    });

    testWidgets(
      'unfinished transcript ends at scale 2 in ${locale.languageCode}',
      (tester) async {
        await tester.pumpWidget(
          app(
            delivery: const HermesMessageDelivery(
              localMessageId: 1,
              status: HermesMessageDeliveryStatus.sent,
              canRetry: false,
              canCancel: false,
              recoveryState: HermesUnfinishedState.awaitingDecision,
            ),
            theme: AppTheme.light,
            size: const Size(225, 640),
            textScale: 2,
            locale: locale,
            onDiscard: (_) {},
          ),
        );
        final row = find.byType(HermesDeliveryStatus);
        final discard = find.byKey(const ValueKey('hermes-discard-1'));
        double end(Finder finder) =>
            rtl ? tester.getTopLeft(finder).dx : tester.getTopRight(finder).dx;
        expect(end(discard), end(row));
      },
    );

    testWidgets(
      'review explanation focus and traversal in ${locale.languageCode}',
      (tester) async {
        final focus = FocusManager.instance;
        final previousStrategy = focus.highlightStrategy;
        addTearDown(() => focus.highlightStrategy = previousStrategy);
        focus.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
        await tester.pumpWidget(
          app(
            delivery: const HermesMessageDelivery(
              localMessageId: 1,
              status: HermesMessageDeliveryStatus.needsReview,
              canRetry: false,
              canCancel: true,
            ),
            theme: AppTheme.light,
            size: const Size(320, 640),
            textScale: 1,
            locale: locale,
            onCancel: (_) {},
            onSendAgain: (_) {},
          ),
        );
        final status = tester.state<HermesDeliveryStatusState>(
          find.byType(HermesDeliveryStatus),
        );
        expect(status.focusReviewStatus(), isTrue);
        await tester.pumpAndSettle();
        final label = find.byKey(const ValueKey('hermes-delivery-1'));
        final detail = find.byKey(const ValueKey('hermes-delivery-detail-1'));
        final l10n = AppLocalizations.of(tester.element(label))!;
        final semantics = tester.ensureSemantics();
        try {
          await tester.pump();
          final explanation = tester
              .getSemantics(
                find.bySemanticsLabel(
                  RegExp(RegExp.escape(l10n.hermesDeliveryNeedsReview)),
                ),
              )
              .getSemanticsData();
          expect(
            explanation.label,
            '${tester.widget<Text>(label).data}\n${tester.widget<Text>(detail).data}',
          );
          expect(explanation.flagsCollection.isFocused, Tristate.isTrue);
          expect(explanation.flagsCollection.isButton, isFalse);
          expect(explanation.flagsCollection.isLiveRegion, isFalse);
          expect(explanation.hasAction(SemanticsAction.tap), isFalse);
        } finally {
          semantics.dispose();
        }
        final ring = find.byKey(
          const ValueKey('hermes-review-explanation-focus-border'),
        );
        expect(ring, findsOneWidget);
        focus.highlightStrategy = FocusHighlightStrategy.alwaysTouch;
        await tester.pumpAndSettle();
        expect(ring, findsNothing);
        expect(focus.primaryFocus, same(Focus.of(tester.element(label))));
        focus.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        final cancel = find.text(l10n.hermesDeliveryDontSendAction);
        expect(focus.primaryFocus, same(Focus.of(tester.element(cancel))));
      },
    );
  }

  for (final (language, expected) in [
    (
      'ru',
      [
        'Перед отправкой новых сообщений нужно проверить более старое сообщение.',
        'Перед отправкой новых сообщений нужно проверить 2 более старых сообщения.',
        'Перед отправкой новых сообщений нужно проверить 5 более старых сообщений.',
        'Перед отправкой новых сообщений нужно проверить 11 более старых сообщений.',
        'Перед отправкой новых сообщений нужно проверить 21 более старое сообщение.',
      ],
    ),
    (
      'uk',
      [
        'Перед надсиланням нових повідомлень потрібно перевірити старіше повідомлення.',
        'Перш ніж надсилати нові повідомлення в цьому чаті, потрібно перевірити 2 попередні повідомлення.',
        'Перш ніж надсилати нові повідомлення в цьому чаті, потрібно перевірити 5 попередніх повідомлень.',
        'Перш ніж надсилати нові повідомлення в цьому чаті, потрібно перевірити 11 попередніх повідомлень.',
        'Перш ніж надсилати нові повідомлення в цьому чаті, потрібно перевірити 21 попереднє повідомлення.',
      ],
    ),
  ]) {
    for (final (index, count) in [1, 2, 5, 11, 21].indexed) {
      testWidgets('review banner shows the $language wording for $count', (
        tester,
      ) async {
        await tester.pumpWidget(
          MaterialApp(
            locale: Locale(language),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: HermesReviewBanner(count: count)),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(expected[index]), findsOneWidget);
      });
    }
  }

  testWidgets(
    'delivery controls fit light dark mobile desktop and large text',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final cases = <({ThemeData theme, Size size, double scale})>[
        (theme: AppTheme.light, size: const Size(320, 640), scale: 2),
        (theme: AppTheme.dark, size: const Size(320, 640), scale: 2),
        (theme: AppTheme.light, size: const Size(1000, 700), scale: 1),
        (theme: AppTheme.dark, size: const Size(1000, 700), scale: 1),
      ];
      for (final current in cases) {
        await tester.pumpWidget(
          app(
            delivery: const HermesMessageDelivery(
              localMessageId: 17,
              status: HermesMessageDeliveryStatus.stoppedRetrying,
              canRetry: true,
              canCancel: false,
            ),
            theme: current.theme,
            size: current.size,
            textScale: current.scale,
            onRetry: (_) {},
          ),
        );
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(find.text('Wiederholungen gestoppt'), findsOneWidget);
        expect(
          find.text('Hermes antwortet möglicherweise trotzdem.'),
          findsOneWidget,
        );
        expect(
          find.bySemanticsLabel(RegExp('Wiederholungen gestoppt')),
          findsOneWidget,
        );
        expect(find.bySemanticsLabel('Erneut versuchen'), findsOneWidget);
        expect(
          tester.getSize(find.byKey(const ValueKey('hermes-retry-17'))).height,
          greaterThanOrEqualTo(44),
        );
      }
      semantics.dispose();
    },
  );

  testWidgets('review explains the decision and wraps both action targets', (
    tester,
  ) async {
    for (final scale in [1.0, 2.0]) {
      await tester.pumpWidget(
        app(
          delivery: const HermesMessageDelivery(
            localMessageId: 21,
            status: HermesMessageDeliveryStatus.needsReview,
            canRetry: false,
            canCancel: true,
            reasonCode: HermesOutboxReasonCode.retryWindowExpired,
          ),
          locale: const Locale('en'),
          theme: AppTheme.light,
          size: const Size(320, 640),
          textScale: scale,
          onCancel: (_) {},
          onSendAgain: (_) {},
        ),
      );
      await tester.pumpAndSettle();
      final detail = find.text(
        "Delivery wasn't confirmed, so it won't be sent again on its own. Hermes may already have it.",
      );
      final cancel = find.widgetWithText(TextButton, "Don't send");
      final resend = find.widgetWithText(TextButton, 'Send again');
      expect(detail, findsOneWidget);
      expect(find.text('Cancel'), findsNothing);
      expect(
        tester.getTopLeft(cancel).dy,
        greaterThan(tester.getTopLeft(detail).dy),
      );
      if (scale == 2) {
        expect(
          tester.getTopLeft(resend).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(cancel).dy),
        );
      } else {
        final before = tester.getTopLeft(cancel);
        final after = tester.getTopLeft(resend);
        expect(
          after.dy > before.dy ||
              (after.dy == before.dy && after.dx > before.dx),
          isTrue,
        );
      }
      for (final button in [cancel, resend]) {
        expect(tester.getSize(button).width, greaterThanOrEqualTo(44));
        expect(tester.getSize(button).height, greaterThanOrEqualTo(44));
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('shows only the action allowed by each delivery state', (
    tester,
  ) async {
    var action = '';
    Future<void> pump(HermesMessageDelivery delivery) => tester.pumpWidget(
      app(
        delivery: delivery,
        theme: AppTheme.light,
        size: const Size(320, 640),
        textScale: 1,
        onRetry: (_) => action = 'retry',
        onCancel: (_) => action = 'cancel',
        onSendAgain: (_) => action = 'sendAgain',
      ),
    );

    await pump(
      const HermesMessageDelivery(
        localMessageId: 3,
        status: HermesMessageDeliveryStatus.queued,
        canRetry: false,
        canCancel: true,
      ),
    );
    expect(find.text('In Warteschlange'), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-cancel-3')), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-retry-3')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('hermes-cancel-3')));
    expect(action, 'cancel');

    action = '';
    await pump(
      const HermesMessageDelivery(
        localMessageId: 3,
        status: HermesMessageDeliveryStatus.needsReview,
        canRetry: false,
        canCancel: true,
      ),
    );
    expect(find.text('Prüfung erforderlich'), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-send-again-3')), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-cancel-3')), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-retry-3')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('hermes-cancel-3')));
    expect(action, 'cancel');
  });

  testWidgets('a successfully sent message says nothing at all', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(
        delivery: const HermesMessageDelivery(
          localMessageId: 9,
          status: HermesMessageDeliveryStatus.sent,
          canRetry: false,
          canCancel: false,
        ),
        theme: AppTheme.light,
        size: const Size(320, 640),
        textScale: 1,
        locale: const Locale('en'),
        onRetry: (_) {},
        onCancel: (_) {},
        onSendAgain: (_) {},
      ),
    );

    expect(find.text('Sent'), findsNothing);
    expect(find.byKey(const ValueKey('hermes-delivery-9')), findsNothing);
    expect(find.byType(Text), findsNothing);
    expect(
      tester.getSize(find.byType(HermesDeliveryStatus)),
      const Size(320, 0),
    );
  });

  testWidgets('mounts every approved delivery label exactly', (tester) async {
    const labels = {
      HermesMessageDeliveryStatus.queued: 'Queued',
      HermesMessageDeliveryStatus.sending: 'Sending',
      HermesMessageDeliveryStatus.notSent: 'Not sent',
      HermesMessageDeliveryStatus.needsReview: 'Needs review',
      HermesMessageDeliveryStatus.canceled: 'Canceled',
      HermesMessageDeliveryStatus.stoppedRetrying: 'Stopped retrying',
    };
    for (final entry in labels.entries) {
      await tester.pumpWidget(
        app(
          delivery: HermesMessageDelivery(
            localMessageId: 9,
            status: entry.key,
            canRetry: false,
            canCancel: false,
          ),
          theme: AppTheme.light,
          size: const Size(320, 640),
          textScale: 1,
          locale: const Locale('en'),
        ),
      );
      expect(find.text(entry.value), findsOneWidget);
    }
  });

  testWidgets(
    'explains only unavailable reply targets and keeps their retry disabled',
    (tester) async {
      final semantics = tester.ensureSemantics();
      var retryCalls = 0;

      await tester.pumpWidget(
        app(
          delivery: const HermesMessageDelivery(
            localMessageId: 31,
            status: HermesMessageDeliveryStatus.notSent,
            canRetry: false,
            canCancel: false,
            reasonCode: HermesOutboxReasonCode.replyTargetUnavailable,
          ),
          theme: AppTheme.light,
          size: const Size(320, 640),
          textScale: 1,
          locale: const Locale('en'),
          onRetry: (_) => retryCalls++,
        ),
      );

      expect(find.text('Not sent'), findsOneWidget);
      expect(
        find.text(
          'The original message is no longer available. '
          'Send a new message instead.',
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hermes-delivery-detail-31')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('hermes-retry-31')), findsNothing);

      final replyFailureLabels = _semanticsLabels(tester);
      expect(
        _labelOccurrences(replyFailureLabels, 'Not sent'),
        1,
        reason: 'Actual semantics labels: $replyFailureLabels',
      );
      expect(
        _labelOccurrences(
          replyFailureLabels,
          'The original message is no longer available. '
          'Send a new message instead.',
        ),
        1,
        reason: 'Actual semantics labels: $replyFailureLabels',
      );

      await tester.pumpWidget(
        app(
          delivery: const HermesMessageDelivery(
            localMessageId: 32,
            status: HermesMessageDeliveryStatus.notSent,
            canRetry: true,
            canCancel: false,
            reasonCode: HermesOutboxReasonCode.remoteRejected,
          ),
          theme: AppTheme.light,
          size: const Size(320, 640),
          textScale: 1,
          locale: const Locale('en'),
          onRetry: (_) => retryCalls++,
        ),
      );

      expect(
        find.textContaining('The original message is no longer available'),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('hermes-delivery-detail-32')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-retry-32')));
      expect(retryCalls, 1);

      await tester.pumpWidget(
        app(
          delivery: const HermesMessageDelivery(
            localMessageId: 33,
            status: HermesMessageDeliveryStatus.needsReview,
            canRetry: false,
            canCancel: true,
          ),
          theme: AppTheme.light,
          size: const Size(320, 640),
          textScale: 1,
          locale: const Locale('en'),
          onCancel: (_) {},
          onSendAgain: (_) {},
        ),
      );

      final actionableLabels = _semanticsLabels(tester);
      expect(_labelOccurrences(actionableLabels, 'Needs review'), 1);
      expect(
        actionableLabels.where((label) => label == "Don't send"),
        hasLength(1),
      );
      expect(
        actionableLabels.where((label) => label == 'Send again'),
        hasLength(1),
      );
      expect(
        tester
            .getSemantics(find.bySemanticsLabel("Don't send"))
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
      );
      expect(
        tester
            .getSemantics(find.bySemanticsLabel('Send again'))
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
      );
      semantics.dispose();
    },
  );

  testWidgets(
    'reply target explanation wraps in light dark and real German copy',
    (tester) async {
      final cases = <({ThemeData theme, Locale locale, String detail})>[
        (
          theme: AppTheme.dark,
          locale: const Locale('en'),
          detail:
              'The original message is no longer available. '
              'Send a new message instead.',
        ),
        (
          theme: AppTheme.light,
          locale: const Locale('de'),
          detail:
              'Die ursprüngliche Nachricht ist nicht mehr verfügbar. '
              'Sende stattdessen eine neue Nachricht.',
        ),
      ];

      for (final current in cases) {
        await tester.pumpWidget(
          app(
            delivery: const HermesMessageDelivery(
              localMessageId: 41,
              status: HermesMessageDeliveryStatus.notSent,
              canRetry: false,
              canCancel: false,
              reasonCode: HermesOutboxReasonCode.replyTargetUnavailable,
            ),
            theme: current.theme,
            size: const Size(240, 640),
            textScale: 2,
            locale: current.locale,
          ),
        );
        await tester.pump();

        final detail = find.text(current.detail);
        expect(detail, findsOneWidget);
        expect(tester.getSize(detail).width, lessThanOrEqualTo(240));
        expect(tester.getSize(detail).height, greaterThan(40));
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'every delivery label helper and action has readable bubble contrast',
    (tester) async {
      for (final preset in AccentPresets.all) {
        for (final brightness in Brightness.values) {
          final theme = AppTheme.fromSeed(preset.color, brightness);
          for (final status in HermesMessageDeliveryStatus.values) {
            await tester.pumpWidget(
              app(
                delivery: HermesMessageDelivery(
                  localMessageId: 21,
                  status: status,
                  canRetry:
                      status == HermesMessageDeliveryStatus.notSent ||
                      status == HermesMessageDeliveryStatus.stoppedRetrying,
                  canCancel:
                      status == HermesMessageDeliveryStatus.queued ||
                      status == HermesMessageDeliveryStatus.sending ||
                      status == HermesMessageDeliveryStatus.needsReview,
                  reasonCode: status == HermesMessageDeliveryStatus.notSent
                      ? HermesOutboxReasonCode.replyTargetUnavailable
                      : status == HermesMessageDeliveryStatus.queued
                      ? HermesOutboxReasonCode.quota
                      : null,
                ),
                theme: theme,
                size: const Size(1000, 700),
                textScale: 1,
                locale: const Locale('en'),
                onRetry: (_) {},
                onCancel: (_) {},
                onSendAgain: (_) {},
              ),
            );
            await tester.pumpAndSettle();
            final background = theme.colorScheme.primaryContainer;
            for (final text in tester.widgetList<Text>(find.byType(Text))) {
              final foreground = text.style?.color;
              if (foreground == null) continue;
              expect(
                AppChroma.contrastRatio(foreground, background),
                greaterThanOrEqualTo(4.5),
                reason:
                    '${preset.name} $brightness $status '
                    '${text.data ?? text.textSpan?.toPlainText()} '
                    '${foreground.toARGB32()} on ${background.toARGB32()}',
              );
            }
            for (final element in find.byType(TextButton).evaluate()) {
              _expectButtonContrast(
                button: element.widget as TextButton,
                context: element,
                surface: background,
                description: '${preset.name} $brightness $status action',
              );
            }
          }
        }
      }
    },
  );
}
