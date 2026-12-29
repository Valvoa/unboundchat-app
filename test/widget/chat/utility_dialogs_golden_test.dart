// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/api_key_required_sheet.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/missing_attachment_recovery_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

enum _Surface { apiKey, missingAttachment, rename }

Widget _host(_Surface surface) => Scaffold(
  body: Consumer(
    builder: (context, ref, _) => TextButton(
      onPressed: () {
        switch (surface) {
          case _Surface.apiKey:
            showAppSheet<void>(
              context: context,
              isScrollControlled: true,
              builder: (_) => const ApiKeyRequiredSheet(),
            );
          case _Surface.missingAttachment:
            showAppDialog<void>(
              context: context,
              builder: (_) => const MissingAttachmentRecoveryDialog(
                fileNames: ['notes.pdf', 'portrait.png'],
              ),
            );
          case _Surface.rename:
            showRenameDialog(
              context,
              ref,
              buildTestConversation(title: 'Trip to Split'),
              AppLocalizations.of(context)!,
            );
        }
      },
      child: const Opacity(opacity: 0, child: Text('open')),
    ),
  ),
);

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final surface in _Surface.values) {
    for (final brightness in Brightness.values) {
      for (final formFactor in DesignGoldenFormFactor.values) {
        testWidgets(
          '${surface.name} ${brightness.name} ${formFactor.name} golden',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              home: _host(surface),
            );
            await tester.tap(find.text('open'));
            await tester.pumpAndSettle();
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile(
                'goldens/${surface.name}_${brightness.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
  }
}
