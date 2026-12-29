// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/missing_attachment_recovery_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

void main() {
  for (final action in MissingAttachmentRecoveryAction.values) {
    testWidgets('names the missing file and returns $action', (tester) async {
      MissingAttachmentRecoveryAction? selected;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  selected = await showDialog<MissingAttachmentRecoveryAction>(
                    context: context,
                    builder: (_) => const MissingAttachmentRecoveryDialog(
                      fileNames: ['missing.txt'],
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.textContaining('missing.txt'), findsOneWidget);
      final button = action == MissingAttachmentRecoveryAction.removeFromRequest
          ? 'Remove from this request'
          : 'Re-attach';
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();
      expect(selected, action);
    });
  }

  testWidgets('a synced attachment offers only removal, not re-attach', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: MissingAttachmentRecoveryDialog(
            fileNames: ['synced.txt'],
            canReattach: false,
          ),
        ),
      ),
    );
    expect(find.text('Remove from this request'), findsOneWidget);
    expect(find.text('Re-attach'), findsNothing);
  });
}
