// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_calc.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_form.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';

void main() {
  for (final locale in ['ru', 'hr', 'de', 'en']) {
    for (final text in ['1,5', '1.5']) {
      testWidgets('$locale form accepts $text and sends a dot decimal', (
        tester,
      ) async {
        final sent = <String>[];
        await tester.pumpWidget(
          createTestApp(
            locale: Locale(locale),
            overrides: const [],
            child: Scaffold(
              body: UiForm(
                block: UiFormBlock(
                  fields: [
                    UiFormField(
                      id: 'n',
                      label: 'Number',
                      kind: UiFormFieldKind.number,
                      min: 1,
                      max: 2,
                      isRequired: true,
                    ),
                  ],
                ),
                onSend: (reply) async {
                  sent.add(reply);
                  return true;
                },
              ),
            ),
          ),
        );
        await tester.enterText(find.byType(TextFormField), text);
        await tester.pumpAndSettle();
        expect(
          tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNotNull,
        );
        await tester.tap(find.byType(FilledButton));
        await tester.pumpAndSettle();
        expect(sent, ['Number: 1.5']);
        final l10n = AppLocalizations.of(tester.element(find.byType(UiForm)))!;
        for (final bad in ['2,5', '0.5', '1.234,5', 'garbage']) {
          await tester.enterText(find.byType(TextFormField), bad);
          await tester.pumpAndSettle();
          expect(find.text(l10n.uiBlockInvalidNumber), findsOneWidget);
          expect(
            tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
            isNull,
          );
        }
      });
      testWidgets('$locale calc updates $text and keeps it on blur', (
        tester,
      ) async {
        await tester.pumpWidget(
          createTestApp(
            locale: Locale(locale),
            overrides: const [],
            child: Scaffold(
              body: UiCalc(
                block:
                    parseUiBlock(
                          '{"type":"calc","inputs":[{"id":"x","label":"Input","min":0,"max":10,"default":2}],"outputs":[{"label":"Double","formula":"x*2"}]}',
                        )
                        as UiCalcBlock,
              ),
            ),
          ),
        );
        await tester.enterText(find.byType(TextField), text);
        await tester.pump();
        expect(find.text('3.00'), findsOneWidget);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
          text,
        );
        expect(tester.widget<Slider>(find.byType(Slider)).value, 1.5);
        expect(find.text('3.00'), findsOneWidget);
      });
    }
  }
}
