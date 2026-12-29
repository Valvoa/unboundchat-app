// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/chat/domain/hermes_message_buttons.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_buttons_bar.dart';
import 'package:unboundchat/features/hermes/hermes_outbox.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    await initTestPreferences();
  });
  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        'buttons ${brightness.name} ${formFactor.logicalSize.width.toInt()}',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          final rows = parseHermesMessageButtons(
            '```buttons\n'
            '[[{"text":"Interesting","send":"/feedback like"},{"text":"Not for me","send":"/feedback dislike"}],'
            '[{"text":"More detail","send":"More detail"},{"text":"Open the source","url":"https://example.com"}]]\n```',
          )!.rows;
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: RepaintBoundary(
                    key: const ValueKey('buttons-golden'),
                    child: Builder(
                      builder: (context) => ColoredBox(
                        color: context.chroma.canvas,
                        child: HermesMessageButtonsBar(
                          rows: rows,
                          targetLocalMessageId: 1,
                          canReply: true,
                          onSend: (_, _) async {},
                          presses: const {
                            0: HermesButtonPress(column: 0, messageId: 2),
                            1: HermesButtonPress(column: 0, messageId: 3),
                          },
                          deliveries: const {
                            3: HermesMessageDelivery(
                              localMessageId: 3,
                              status: HermesMessageDeliveryStatus.sending,
                              canRetry: false,
                              canCancel: true,
                            ),
                          },
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          expect(tester.takeException(), isNull);
          await expectLater(
            find.byKey(const ValueKey('buttons-golden')),
            matchesGoldenFile(
              'goldens/hermes_buttons_${brightness.name}_${formFactor.logicalSize.width.toInt()}.png',
            ),
          );
        },
      );
    }
  }
}
