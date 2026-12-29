// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_delivery_status.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

const _en = 'The server is busy or limiting requests right now.';
const _ru = 'Сервер сейчас занят или ограничивает запросы.';
final _detail = find.byKey(const ValueKey('hermes-delivery-detail-1'));
final _cancel = find.byKey(const ValueKey('hermes-cancel-1'));

Widget _app({
  String language = 'en',
  double width = 320,
  double scale = 1,
  bool dark = false,
  HermesDeliveryPlacement placement = HermesDeliveryPlacement.transcript,
  HermesMessageDeliveryStatus status = HermesMessageDeliveryStatus.queued,
  HermesUnfinishedState? recovery,
  ValueChanged<int>? onCancel,
}) => MaterialApp(
  locale: Locale(language),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  theme: dark ? AppTheme.dark : AppTheme.light,
  home: Scaffold(
    body: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(scale)),
        child: ColoredBox(
          color: Theme.of(context).colorScheme.primaryContainer,
          child: SizedBox(
            width: width,
            child: HermesDeliveryStatus(
              delivery: HermesMessageDelivery(
                localMessageId: 1,
                status: status,
                canRetry: false,
                canCancel: true,
                reasonCode: HermesOutboxReasonCode.quota,
                recoveryState: recovery,
              ),
              placement: placement,
              onCancel: onCancel ?? (_) {},
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('queued quota explains the limit and preserves Cancel', (
    tester,
  ) async {
    final cancelled = <int>[];
    for (final (language, label, copy) in [
      ('en', 'Queued', _en),
      ('ru', 'В очереди', _ru),
    ]) {
      await tester.pumpWidget(
        _app(language: language, onCancel: cancelled.add),
      );
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      expect(find.text(copy), findsOneWidget);
      expect(
        tester.getTopLeft(_detail).dy,
        greaterThan(tester.getTopLeft(find.text(label)).dy),
      );
      expect(find.byKey(const ValueKey('hermes-retry-1')), findsNothing);
      expect(find.byKey(const ValueKey('hermes-report-1')), findsNothing);
      final labels = <String>[];
      var cancelTaps = 0;
      void inspect(SemanticsNode node) {
        if (node.isMergedIntoParent) return;
        final data = node.getSemanticsData();
        labels.add(data.label);
        if (data.label == (language == 'en' ? 'Cancel' : 'Отмена') &&
            data.hasAction(SemanticsAction.tap)) {
          cancelTaps++;
        }
        node.visitChildren((child) {
          inspect(child);
          return true;
        });
      }

      inspect(
        tester
            .binding
            .renderViews
            .single
            .owner!
            .semanticsOwner!
            .rootSemanticsNode!,
      );
      final spoken = labels.join('\n');
      expect(label.allMatches(spoken), hasLength(1));
      expect(copy.allMatches(spoken), hasLength(1));
      expect(cancelTaps, 1, reason: spoken);
      await tester.tap(_cancel);
    }
    expect(cancelled, [1, 1]);
  });
  testWidgets('quota detail is exclusive to automatic queued retries', (
    tester,
  ) async {
    for (final status in HermesMessageDeliveryStatus.values) {
      await tester.pumpWidget(
        _app(
          status: status,
          recovery: status == HermesMessageDeliveryStatus.queued
              ? HermesUnfinishedState.awaitingDecision
              : null,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(_en), findsNothing);
    }
  });
  testWidgets('narrow quota detail remains readable in both placements', (
    tester,
  ) async {
    for (final language in ['en', 'ru', 'ar']) {
      for (final dark in [false, true]) {
        for (final width in [240.0, 320.0]) {
          for (final placement in HermesDeliveryPlacement.values) {
            await tester.pumpWidget(
              _app(
                language: language,
                width: width,
                scale: 2,
                dark: dark,
                placement: placement,
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            expect(tester.getSize(_detail).width, lessThanOrEqualTo(width));
            expect(
              tester.widget<Text>(_detail).textAlign,
              placement == HermesDeliveryPlacement.transcript
                  ? TextAlign.end
                  : TextAlign.start,
            );
            expect(
              tester.getSize(_cancel).shortestSide,
              greaterThanOrEqualTo(44),
            );
          }
        }
      }
    }
  });
}
