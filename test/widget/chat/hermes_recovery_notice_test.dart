// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_recovery_notice.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadDesignGoldenFonts();
    await initTestPreferences();
  });

  testWidgets('history gap stays above old history; recovery stays at newest', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    final messages = [
      for (var index = 1; index <= 30; index++)
        Message(
          id: index,
          conversationId: 1,
          content: 'History message $index ${List.filled(8, 'text ').join()}',
          role: index.isEven ? MessageRole.user : MessageRole.assistant,
          status: MessageStatus.sent,
          createdAt: DateTime.utc(2026, 1, 1, 0, index),
          webSearchUsed: false,
          localRevision: 0,
          pendingSync: false,
          isDeleted: false,
        ),
    ];

    Widget history(String? notice) => createTestApp(
      overrides: const [],
      child: Scaffold(
        body: HermesMessageHistory(
          messages: messages,
          controller: controller,
          statusNotice: notice,
        ),
      ),
    );

    await tester.pumpWidget(history(null));
    await tester.pumpAndSettle();
    final newestItem = find.byKey(
      const ValueKey('hermes-newest-message-and-notice'),
    );
    final newestElement = tester.element(newestItem);
    var column = tester.widget<Column>(newestItem);
    expect(column.children, hasLength(1));
    final newestMessage = find.descendant(
      of: newestItem,
      matching: find.byKey(const ValueKey('hermes-message-30')),
    );
    expect(newestMessage, findsOneWidget);
    final newestMessageElement = tester.element(newestMessage);

    const notice =
        'Some earlier activity from this agent may be missing. '
        'Messages saved on this device are still here.';
    await tester.pumpWidget(history(notice));
    await tester.pump();

    expect(tester.element(newestItem), same(newestElement));
    column = tester.widget<Column>(newestItem);
    expect(column.children, hasLength(1));
    expect(newestMessage, findsOneWidget);
    expect(tester.element(newestMessage), same(newestMessageElement));
    expect(find.byType(HermesRecoveryNotice), findsNothing);

    controller.scrollToMessage(
      messageIndex: 0,
      messageCount: messages.length,
      duration: Duration.zero,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hermes-message-1')), findsOneWidget);
    expect(controller.isAtBottom, isFalse);
    final oldMessage = find.byKey(const ValueKey('hermes-message-1'));
    final oldMessageElement = tester.element(oldMessage);
    expect(find.byType(HermesRecoveryNotice), findsOneWidget);
    expect(
      tester.getBottomLeft(find.byType(HermesRecoveryNotice)).dy,
      lessThanOrEqualTo(tester.getTopLeft(oldMessage).dy),
    );

    await tester.pumpWidget(
      history(
        'This agent\u2019s connection needs recovery. '
        'Your saved messages are still here.',
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('hermes-message-1')), findsOneWidget);
    expect(controller.isAtBottom, isFalse);
    expect(tester.element(oldMessage), same(oldMessageElement));
    expect(find.byType(HermesRecoveryNotice), findsNothing);
    controller.scrollToBottom();
    await tester.pumpAndSettle();
    expect(find.byType(HermesRecoveryNotice), findsOneWidget);
    expect(
      tester.getTopLeft(find.byType(HermesRecoveryNotice)).dy,
      greaterThan(tester.getTopLeft(newestMessage).dy),
    );
    expect(find.byType(SelectionArea), findsOneWidget);
  });

  testWidgets('empty Arabic notice renders at 2x above a short composer', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = HermesMessageHistoryController();

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        locale: const Locale('ar'),
        theme: AppTheme.dark,
        child: Builder(
          builder: (context) {
            final l10n = AppLocalizations.of(context)!;
            return MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2),
                viewInsets: const EdgeInsets.only(bottom: 120),
                disableAnimations: true,
                accessibleNavigation: true,
              ),
              child: AppCanvas(
                child: Scaffold(
                  body: Column(
                    children: [
                      Expanded(
                        child: HermesMessageHistory(
                          messages: const [],
                          controller: controller,
                          statusNotice: l10n.hermesRecoveryBlockedNotice,
                        ),
                      ),
                      HermesChatInput(onSend: (_) async {}, enabled: false),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(
      tester.element(find.byType(HermesRecoveryNotice)),
    )!;
    expect(tester.takeException(), isNull);
    expect(find.byType(SelectionArea), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-message-history')),
      findsOneWidget,
    );
    expect(find.text(l10n.hermesRecoveryBlockedNotice), findsOneWidget);
    final noticeText = tester.widget<Text>(
      find.text(l10n.hermesRecoveryBlockedNotice),
    );
    expect(noticeText.maxLines, isNull);
    final semanticsHandle = tester.ensureSemantics();
    expect(
      tester
          .getSemantics(find.byKey(const ValueKey('hermes-recovery-notice')))
          .label,
      l10n.hermesRecoveryBlockedNotice,
    );
    semanticsHandle.dispose();
    final sendSize = tester.getSize(
      find.byKey(const ValueKey('hermes-send-button')),
    );
    expect(sendSize.width, greaterThanOrEqualTo(44));
    expect(sendSize.height, greaterThanOrEqualTo(44));
    expect(
      Directionality.of(tester.element(find.byType(HermesRecoveryNotice))),
      TextDirection.rtl,
    );
  });
}
