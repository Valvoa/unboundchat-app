// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('chat setup and the v2 composer remain discoverable', () {
    final appBar = File(
      'lib/features/chat/presentation/widgets/chat_app_bar.dart',
    ).readAsStringSync();
    final emptyState = File(
      'lib/features/chat/presentation/widgets/chat_empty_state.dart',
    ).readAsStringSync();
    final composer = File(
      'lib/features/chat/presentation/widgets/chat_input.dart',
    ).readAsStringSync();

    for (final restored in [
      '_TopBarModelChip',
      'ModelSelectionRoute',
      'systemPromptLabel',
      'showSystemPromptSheet',
    ]) {
      expect(appBar, contains(restored), reason: '$restored must stay visible');
    }
    expect(emptyState, contains('openChatEnginePicker(context, ref)'));
    expect(emptyState, contains('semanticLabel: l10n.chooseModel'));
    expect(emptyState, isNot(contains('ModelSelectorIndicator')));
    expect(composer, contains('RuntimeComposerIntentChip'));
    expect(
      File(
        'lib/features/chat/presentation/widgets/chat_input/'
        'composer_setup_chip.dart',
      ).existsSync(),
      isFalse,
    );
    expect(
      File(
        'lib/features/chat/presentation/widgets/chat_input/'
        'composer_mode_selector.dart',
      ).existsSync(),
      isFalse,
    );
  });
}
