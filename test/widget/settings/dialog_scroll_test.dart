// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/missing_attachment_recovery_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/diagnostic_log_export_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/account_section.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/rename_dialog.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/dialog_scroll.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  testWidgets(
    'recovery warning stays readable before creating an email account',
    (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [isAnonymousSyncAccountProvider.overrideWithValue(true)],
          child: Scaffold(body: accountSectionTiles(showDevices: false).last),
        ),
      );
      await tester.tap(find.text('Anonymous Account'));
      await tester.pumpAndSettle();
      await expectDialogScroll(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    },
  );
  testWidgets(
    'German rename field scrolls above the keyboard at double text size',
    (tester) async {
      await tester.pumpWidget(
        createTestApp(
          locale: const Locale('de'),
          overrides: const [],
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () => showRenameDialog(
                context,
                title: AppLocalizations.of(context)!.renameConversation,
                initial: 'Trip',
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await expectDialogScroll(tester, keyboard: 280);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    },
  );
  for (final edit in [true, false]) {
    testWidgets(
      edit
          ? 'edit message scrolls above the keyboard'
          : 'both export options are reachable at large text sizes',
      (tester) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Builder(
              builder: (context) => TextButton(
                onPressed: () {
                  if (edit) {
                    showAppDialog<String>(
                      context: context,
                      builder: (_) => const EditMessageDialog(
                        initialContent:
                            'one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven',
                        selectedModelName: 'Model',
                        laterMessageCount: 4,
                      ),
                    );
                  } else {
                    showDiagnosticLogExport(context);
                  }
                },
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await expectDialogScroll(
          tester,
          keyboard: edit ? 280 : 0,
          scale: edit ? 1 : 2,
          onResized: edit
              ? () async {
                  final field = tester.state<EditableTextState>(
                    find.byType(EditableText),
                  );
                  expect(field.widget.focusNode.hasFocus, isTrue);
                  final controller = field.widget.controller;
                  tester.testTextInput.enterText('${controller.text}!');
                  await tester.pumpAndSettle();
                  final render = field.renderEditable;
                  final caret = render.getLocalRectForCaret(
                    controller.selection.extent,
                  );
                  final point = render.localToGlobal(caret.center);
                  expect(
                    tester
                        .getRect(find.byType(Scrollable).first)
                        .contains(point),
                    isTrue,
                  );
                }
              : null,
        );
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
      },
    );
  }
}
