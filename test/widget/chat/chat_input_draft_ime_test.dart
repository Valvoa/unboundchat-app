// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/chat/data/providers/draft_provider.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

Finder get _field => find.byKey(const ValueKey(ScenarioKeys.chatInput));

Future<void> _withComposer(
  WidgetTester tester, {
  required Future<void> Function(List<String> sent) body,
  List<Override> extraOverrides = const [],
}) async {
  final (:overrides, :db) = createTestOverrides(models: [testModelClaude35]);
  final facade = FakeAgentRuntimeFacade();
  final sent = <String>[];
  try {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(),
          selectedModelKeyProvider.overrideWithBuild(
            (_, notifier) => testModelClaude35.uniqueKey,
          ),
          agentRuntimeFacadeProvider.overrideWithValue(facade),
          runtimeComposerSkillsProvider.overrideWith(
            (_) => Stream.value(const [
              RuntimeComposerSkill(name: 'tracker', description: 'Track notes'),
            ]),
          ),
          ...extraOverrides,
        ],
        child: Scaffold(
          body: ChatInput(
            onSend: (text, _, {onAccepted}) {
              sent.add(text);
              return true;
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await body(sent);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    await facade.dispose();
    await db.close();
  }
}

void main() {
  setUp(() async {
    await initTestPreferences(values: {'helper_transcription_enabled': false});
    PlatformUI.debugIsDesktopOverride = true;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  testWidgets('accepted retry clears the matching mounted draft', (
    tester,
  ) async {
    await _withComposer(
      tester,
      body: (_) async {
        await tester.enterText(_field, 'Retry these words');
        final container = ProviderScope.containerOf(tester.element(_field));
        final snapshot = container
            .read(draftProvider.notifier)
            .captureSubmittedDraft(null);
        await snapshot.clear();
        await tester.pump();
        expect(tester.widget<TextField>(_field).controller!.text, isEmpty);
      },
    );
  });

  testWidgets('accepted retry keeps a draft edited while retry starts', (
    tester,
  ) async {
    await _withComposer(
      tester,
      body: (_) async {
        await tester.enterText(_field, 'Retry these words');
        final container = ProviderScope.containerOf(tester.element(_field));
        final snapshot = container
            .read(draftProvider.notifier)
            .captureSubmittedDraft(null);
        await tester.enterText(_field, 'New words');
        await snapshot.clear();
        await tester.pump();
        expect(tester.widget<TextField>(_field).controller!.text, 'New words');
      },
    );
  });

  testWidgets('cold draft hydration restores a mounted untouched composer', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('draft_new', 'Restored unsent words');
    final held = Completer<SharedPreferences>();
    await _withComposer(
      tester,
      extraOverrides: [
        localDataSharedPreferencesProvider.overrideWith((_, _) => held.future),
      ],
      body: (_) async {
        expect(tester.widget<TextField>(_field).controller!.text, isEmpty);
        held.complete(prefs);
        await tester.pump();
        await tester.pump();
        expect(
          tester.widget<TextField>(_field).controller!.text,
          'Restored unsent words',
        );
      },
    );
  });

  testWidgets('late hydration cannot overwrite an edit followed by deletion', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('draft_new', 'Obsolete persisted draft');
    final held = Completer<SharedPreferences>();
    await _withComposer(
      tester,
      extraOverrides: [
        localDataSharedPreferencesProvider.overrideWith((_, _) => held.future),
      ],
      body: (_) async {
        await tester.enterText(_field, 'Current edit');
        await tester.enterText(_field, '');
        held.complete(prefs);
        await tester.pump();
        await tester.pump();
        expect(tester.widget<TextField>(_field).controller!.text, isEmpty);
      },
    );
  });

  for (final key in [
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
  ]) {
    testWidgets('${key.keyLabel} commits IME text before one later send', (
      tester,
    ) async {
      await _withComposer(
        tester,
        body: (sent) async {
          await tester.tap(_field);
          final controller = tester.widget<TextField>(_field).controller!;
          controller.value = const TextEditingValue(
            text: '日本語',
            selection: TextSelection.collapsed(offset: 3),
            composing: TextRange(start: 0, end: 3),
          );
          await tester.pump();
          await tester.sendKeyEvent(key);
          await tester.pump();
          expect(sent, isEmpty);
          expect(controller.text, '日本語');
          controller.value = controller.value.copyWith(
            composing: TextRange.empty,
          );
          await tester.pump();
          await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyEvent(key);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await tester.pump();
          expect(sent, ['日本語']);
        },
      );
    });
  }

  testWidgets('IME candidate Enter does not select a slash suggestion', (
    tester,
  ) async {
    await _withComposer(
      tester,
      body: (sent) async {
        await tester.tap(_field);
        final controller = tester.widget<TextField>(_field).controller!;
        controller.value = const TextEditingValue(
          text: '/t',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 1, end: 2),
        );
        await tester.pump();
        final suggestion = find.byKey(
          const ValueKey('runtime-composer-suggestion-tracker'),
        );
        expect(suggestion, findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(sent, isEmpty);
        expect(controller.text, '/t');
        expect(suggestion, findsOneWidget);
      },
    );
  });
}
