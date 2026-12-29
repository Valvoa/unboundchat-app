// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_key_setup_strip.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);
  for (final locale in ['en', 'de', 'ru']) {
    for (final brightness in Brightness.values) {
      for (final width in [320.0, 412.0]) {
        for (final scale in [1.0, 1.3]) {
          for (final subscription in [false, true]) {
            testWidgets(
              '$locale ${brightness.name} $width scale $scale subscription=$subscription',
              (tester) async {
                tester.view.physicalSize = Size(width, 640);
                tester.view.devicePixelRatio = 1;
                addTearDown(tester.view.reset);
                final semantics = tester.ensureSemantics();
                var taps = 0;
                late String message;
                late String action;
                await pumpDesignGolden(
                  tester,
                  brightness: brightness,
                  formFactor: DesignGoldenFormFactor.mobile,
                  locale: Locale(locale),
                  textScale: scale,
                  home: Scaffold(
                    body: Column(
                      children: [
                        Builder(
                          builder: (context) {
                            final l = AppLocalizations.of(context)!;
                            message = subscription
                                ? l.subscriptionRequiresApiKeyDescription
                                : l.freeMessagesRemaining(2);
                            action = subscription
                                ? l.setUpApiKey
                                : l.setUpApiKeyForMore;
                            return ChatKeySetupStrip(
                              icon: subscription
                                  ? AppIcons.key
                                  : AppIcons.warningAmberRounded,
                              message: message,
                              actionLabel: action,
                              warning: !subscription,
                              onAction: () => taps++,
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                );
                expect(tester.takeException(), isNull);
                expect(find.text(message), findsOneWidget);
                final text = tester.widget<Text>(find.text(message));
                expect(text.maxLines, isNull);
                expect(text.overflow, isNot(TextOverflow.ellipsis));
                final paragraph = tester.renderObject<RenderParagraph>(
                  find.text(message),
                );
                expect(paragraph.didExceedMaxLines, isFalse);
                final strip = find.byType(ChatKeySetupStrip);
                expect(tester.getSize(strip).height, greaterThanOrEqualTo(44));
                final button = find.bySemanticsLabel('$message. $action');
                expect(button, findsOneWidget);
                expect(
                  tester.getSemantics(button).flagsCollection.isButton,
                  isTrue,
                );
                var buttonCount = 0;
                void countButtons(SemanticsNode node) {
                  if (node.flagsCollection.isButton) buttonCount++;
                  node.visitChildren((child) {
                    countButtons(child);
                    return true;
                  });
                }

                countButtons(
                  tester
                      .binding
                      .renderViews
                      .single
                      .owner!
                      .semanticsOwner!
                      .rootSemanticsNode!,
                );
                expect(buttonCount, 1);
                await tester.tap(find.text(message));
                await tester.pump();
                expect(taps, 1);
                semantics.dispose();
              },
            );
          }
        }
      }
    }
  }

  testWidgets('strip action opens API key setup', (tester) async {
    final setup = createTestOverrides(hasApiKey: false);
    await tester.pumpWidget(
      createTestApp(
        overrides: setup.overrides,
        child: Scaffold(
          body: Builder(
            builder: (context) {
              final l = AppLocalizations.of(context)!;
              return Column(
                children: [
                  ChatKeySetupStrip(
                    icon: AppIcons.key,
                    message: l.apiKeyRequiredDescription,
                    actionLabel: l.setUpApiKey,
                    onAction: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const ApiKeySetupScreen(
                          provider: ApiProvider.openRouter,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ChatKeySetupStrip));
    await tester.pumpAndSettle();
    expect(find.byType(ApiKeySetupScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(setup.db.close);
  });
}
