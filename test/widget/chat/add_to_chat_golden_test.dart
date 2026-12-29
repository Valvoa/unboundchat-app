// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/add_to_chat_sheet.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} add to chat golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 600,
                  maxHeight: 200,
                ),
                child: Builder(
                  builder: (context) => RepaintBoundary(
                    key: const ValueKey('add-to-chat-golden-surface'),
                    child: Material(
                      color: context.chroma.surface,
                      child: AddToChatSheet(
                        onPickImage: () {},
                        onTakePhoto: () {},
                        onPickDocument: () {},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await expectLater(
          find.byKey(const ValueKey('add-to-chat-golden-surface')),
          matchesGoldenFile(
            'goldens/add_to_chat_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
