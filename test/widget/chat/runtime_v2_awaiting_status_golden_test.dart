// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/chat/presentation/widgets/runtime_v2_awaiting_status.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

const _boundary = ValueKey('runtime-awaiting-status-golden');

void main() {
  setUpAll(loadDesignGoldenFonts);

  // The line that replaces "Thinking…" while a v2 run waits on an approval.
  // The run card above it has its own goldens; this one pins only the line.
  for (final brightness in Brightness.values) {
    testWidgets('waiting line of a v2 turn (${brightness.name}) golden', (
      tester,
    ) async {
      const formFactor = DesignGoldenFormFactor.mobile;
      prepareDesignGoldenViewport(tester, formFactor);
      await initTestPreferences();
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: formFactor,
        home: Scaffold(
          body: Center(
            child: RepaintBoundary(
              key: _boundary,
              child: Builder(
                builder: (context) => ColoredBox(
                  color: context.chroma.canvas,
                  child: SizedBox(
                    width: formFactor.logicalSize.width,
                    child: Padding(
                      // The transcript gutter plus the line's own inset.
                      padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
                      child: Align(
                        alignment: AlignmentDirectional.centerStart,
                        heightFactor: 1,
                        child: RuntimeAwaitingStatus(
                          label: AppLocalizationsEn()
                              .agentPermissionWaitingForConfirmation,
                          onTap: () {},
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await expectLater(
        find.byKey(_boundary),
        matchesGoldenFile(
          'goldens/runtime_awaiting_status_${brightness.name}_mobile.png',
        ),
      );
    });
  }
}
