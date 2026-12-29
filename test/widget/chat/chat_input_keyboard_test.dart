// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

const _owner = ValueKey('shortcut-attachment-owner');

Future<void> _withComposer(
  WidgetTester tester, {
  required bool hermes,
  required Future<void> Function(Finder field, List<String> sent) body,
  ValueNotifier<bool>? enabledState,
  bool loading = false,
  Completer<void>? settlement,
}) async {
  final (:overrides, :db) = createTestOverrides(models: [testModelClaude35]);
  final facade = FakeAgentRuntimeFacade();
  final sent = <String>[];
  final admission = enabledState ?? ValueNotifier(true);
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
        ],
        child: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: admission,
            builder: (context, enabled, child) => hermes
                ? HermesChatInput(
                    enabled: enabled,
                    onSend: (text) async {
                      sent.add(text);
                      await settlement?.future;
                    },
                  )
                : ChatInput(
                    attachmentOwner: _owner,
                    enabled: enabled,
                    isLoading: loading,
                    onSend: (text, attachments, {onAccepted}) async {
                      sent.add(text);
                      await settlement?.future;
                      return true;
                    },
                  ),
          ),
        ),
      ),
    );
    await tester.pump();
    final field = find.byKey(
      ValueKey(hermes ? 'hermes-text-field' : ScenarioKeys.chatInput),
    );
    await body(field, sent);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    await facade.dispose();
    await db.close();
    if (enabledState == null) admission.dispose();
  }
}

TextEditingController _controller(WidgetTester tester, Finder field) =>
    tester.widget<TextField>(field).controller!;

String get _platform => switch (defaultTargetPlatform) {
  TargetPlatform.macOS => 'macos',
  TargetPlatform.windows => 'windows',
  _ => 'linux',
};

Future<void> _newline(WidgetTester tester, Finder field) async {
  final value = _controller(tester, field).value;
  tester.testTextInput.updateEditingValue(
    value.replaced(value.selection, '\n'),
  );
  // Linux sends this action after inserting the newline. It must not send twice.
  await tester.testTextInput.receiveAction(TextInputAction.newline);
  await tester.pump();
}

Future<void> _shortcut(
  WidgetTester tester,
  Finder field, {
  required bool ime,
  LogicalKeyboardKey key = LogicalKeyboardKey.enter,
}) async {
  await simulateKeyDownEvent(LogicalKeyboardKey.shiftLeft, platform: _platform);
  if (ime) {
    await _newline(tester, field);
  } else {
    // The legacy Windows simulator has no numpad Enter encoding.
    final platform = key == LogicalKeyboardKey.numpadEnter
        ? 'linux'
        : _platform;
    await simulateKeyDownEvent(key, platform: platform);
    await simulateKeyUpEvent(key, platform: platform);
  }
  await simulateKeyUpEvent(LogicalKeyboardKey.shiftLeft, platform: _platform);
  await tester.pump();
}

void _test(
  String name,
  WidgetTesterCallback body, {
  TargetPlatform platform = TargetPlatform.linux,
}) {
  testWidgets(name, (tester) async {
    debugDefaultTargetPlatformOverride = platform;
    PlatformUI.debugIsDesktopOverride =
        platform != TargetPlatform.android && platform != TargetPlatform.iOS;
    try {
      await body(tester);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      PlatformUI.debugIsDesktopOverride = null;
    }
  });
}

void main() {
  setUp(() async {
    await initTestPreferences(values: {'helper_transcription_enabled': false});
  });

  for (final hermes in [false, true]) {
    final name = hermes ? 'Hermes' : 'ordinary';
    for (final platform in [
      TargetPlatform.linux,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    ]) {
      for (final key in [
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.numpadEnter,
      ]) {
        _test(
          '$name $platform ${key.keyLabel} newline; Shift sends',
          (tester) async {
            await _withComposer(
              tester,
              hermes: hermes,
              body: (field, sent) async {
                await tester.enterText(field, 'Hello');
                await tester.pump();
                expect(
                  find.byTooltip('Send message (Shift+Enter)'),
                  findsOneWidget,
                );
                final rawPlatform = key == LogicalKeyboardKey.numpadEnter
                    ? 'linux'
                    : _platform;
                expect(
                  await simulateKeyDownEvent(key, platform: rawPlatform),
                  isFalse,
                );
                await simulateKeyUpEvent(key, platform: rawPlatform);
                await _newline(tester, field);
                expect(sent, isEmpty);
                expect(_controller(tester, field).text, 'Hello\n');
                await _shortcut(tester, field, ime: false, key: key);
                expect(sent, ['Hello']);
                expect(_controller(tester, field).text, isEmpty);
              },
            );
          },
          platform: platform,
        );
      }
    }

    for (final ime in [false, true]) {
      final path = ime ? 'IM newline' : 'key event';
      _test('$name Linux $path respects disabled admission', (tester) async {
        final enabled = ValueNotifier(true);
        try {
          await _withComposer(
            tester,
            hermes: hermes,
            enabledState: enabled,
            body: (field, sent) async {
              await tester.enterText(field, 'Keep draft');
              enabled.value = false;
              await tester.pump();
              await _shortcut(tester, field, ime: ime);
              expect(sent, isEmpty);
              expect(_controller(tester, field).text, 'Keep draft');
            },
          );
        } finally {
          enabled.dispose();
        }
      });

      _test('$name Linux $path guards empty and whitespace drafts', (
        tester,
      ) async {
        await _withComposer(
          tester,
          hermes: hermes,
          body: (field, sent) async {
            for (final draft in ['', '   ']) {
              await tester.enterText(field, draft);
              await _shortcut(tester, field, ime: ime);
              expect(sent, isEmpty);
              expect(_controller(tester, field).text, draft);
            }
          },
        );
      });

      _test('$name Linux $path retains the submission lock and next draft', (
        tester,
      ) async {
        final settlement = Completer<void>();
        await _withComposer(
          tester,
          hermes: hermes,
          settlement: settlement,
          body: (field, sent) async {
            await tester.enterText(field, 'First');
            await _shortcut(tester, field, ime: ime);
            expect(sent, ['First']);
            await tester.enterText(field, 'Next');
            await _shortcut(tester, field, ime: ime);
            expect(sent, ['First']);
            expect(_controller(tester, field).text, 'Next');
            settlement.complete();
            await tester.pump();
            await _shortcut(tester, field, ime: ime);
            expect(sent, ['First', 'Next']);
          },
        );
      });

      _test(
        '$name Linux $path never sends active or just-committed composition',
        (tester) async {
          await _withComposer(
            tester,
            hermes: hermes,
            body: (field, sent) async {
              await tester.enterText(field, '日本語');
              final controller = _controller(tester, field);
              controller.value = controller.value.copyWith(
                composing: const TextRange(start: 0, end: 3),
              );
              await _shortcut(tester, field, ime: ime);
              expect(sent, isEmpty);
              // Also cover an IM commit that clears composing while inserting
              // the newline. The old value must protect that candidate commit.
              controller.value = const TextEditingValue(
                text: '日本語',
                selection: TextSelection.collapsed(offset: 3),
                composing: TextRange(start: 0, end: 3),
              );
              await simulateKeyDownEvent(
                LogicalKeyboardKey.shiftLeft,
                platform: 'linux',
              );
              tester.testTextInput.updateEditingValue(
                const TextEditingValue(
                  text: '日本語\n',
                  selection: TextSelection.collapsed(offset: 4),
                ),
              );
              await simulateKeyUpEvent(
                LogicalKeyboardKey.shiftLeft,
                platform: 'linux',
              );
              await tester.pump();
              expect(sent, isEmpty);
              expect(controller.text, '日本語\n');
            },
          );
        },
      );

      _test('$name Linux $path cannot repeat into a subsequent draft', (
        tester,
      ) async {
        await _withComposer(
          tester,
          hermes: hermes,
          body: (field, sent) async {
            await tester.enterText(field, 'First');
            await simulateKeyDownEvent(
              LogicalKeyboardKey.shiftLeft,
              platform: 'linux',
            );
            if (ime) {
              await _newline(tester, field);
            } else {
              await simulateKeyDownEvent(
                LogicalKeyboardKey.enter,
                platform: 'linux',
              );
            }
            await tester.pump();
            expect(sent, ['First']);
            await tester.enterText(field, 'Next');
            for (var repeat = 0; repeat < 2; repeat++) {
              if (ime) {
                await _newline(tester, field);
              } else {
                await tester.sendKeyRepeatEvent(
                  LogicalKeyboardKey.enter,
                  platform: 'linux',
                );
              }
            }
            if (!ime) {
              await simulateKeyUpEvent(
                LogicalKeyboardKey.enter,
                platform: 'linux',
              );
            }
            await simulateKeyUpEvent(
              LogicalKeyboardKey.shiftLeft,
              platform: 'linux',
            );
            expect(sent, ['First']);
            expect(_controller(tester, field).text, 'Next');
            await _shortcut(tester, field, ime: ime);
            expect(sent, ['First', 'Next']);
          },
        );
      });

      for (final highlighted in [false, true]) {
        _test(
          '$name Linux $path respects suggestions highlighted=$highlighted',
          (tester) async {
            await _withComposer(
              tester,
              hermes: hermes,
              body: (field, sent) async {
                await tester.enterText(field, hermes ? '/st' : '/le');
                await tester.pump();
                if (highlighted) {
                  await tester.sendKeyEvent(
                    LogicalKeyboardKey.arrowDown,
                    platform: 'linux',
                  );
                }
                await _shortcut(tester, field, ime: ime);
                expect(sent, isEmpty);
                expect(
                  _controller(tester, field).text,
                  ime
                      ? (hermes ? '/st\n' : '/le\n')
                      : highlighted
                      ? (hermes ? '/stop' : '/learn ')
                      : (hermes ? '/st' : '/le'),
                );
              },
            );
          },
        );
      }
    }

    _test('$name Linux composition cannot hide shortcut release', (
      tester,
    ) async {
      await _withComposer(
        tester,
        hermes: hermes,
        body: (field, sent) async {
          await tester.enterText(field, 'First');
          await simulateKeyDownEvent(
            LogicalKeyboardKey.shiftLeft,
            platform: 'linux',
          );
          await simulateKeyDownEvent(
            LogicalKeyboardKey.enter,
            platform: 'linux',
          );
          await tester.pump();
          expect(sent, ['First']);
          final controller = _controller(tester, field);
          controller.value = const TextEditingValue(
            text: '日本語',
            selection: TextSelection.collapsed(offset: 3),
            composing: TextRange(start: 0, end: 3),
          );
          await simulateKeyUpEvent(LogicalKeyboardKey.enter, platform: 'linux');
          await simulateKeyUpEvent(
            LogicalKeyboardKey.shiftLeft,
            platform: 'linux',
          );
          expect(sent, ['First']);
          controller.value = controller.value.copyWith(
            composing: TextRange.empty,
          );
          await _shortcut(tester, field, ime: false);
          expect(sent, ['First', '日本語']);
        },
      );
    });

    _test('$name Linux IM newline preserves selected text and caret', (
      tester,
    ) async {
      final settlement = Completer<void>();
      await _withComposer(
        tester,
        hermes: hermes,
        settlement: settlement,
        body: (field, sent) async {
          await tester.enterText(field, 'Hello world');
          final controller = _controller(tester, field);
          controller.selection = const TextSelection(
            baseOffset: 2,
            extentOffset: 8,
          );
          final before = controller.value;
          await _shortcut(tester, field, ime: true);
          expect(sent, ['Hello world']);
          expect(controller.value, before);
          settlement.complete();
          await tester.pump();
        },
      );
    });

    _test('$name Linux shifted multiline paste is never a send', (
      tester,
    ) async {
      await _withComposer(
        tester,
        hermes: hermes,
        body: (field, sent) async {
          await tester.enterText(field, 'Hello');
          await simulateKeyDownEvent(
            LogicalKeyboardKey.shiftLeft,
            platform: 'linux',
          );
          tester.testTextInput.updateEditingValue(
            const TextEditingValue(
              text: 'Hello\npasted\ntext',
              selection: TextSelection.collapsed(offset: 17),
            ),
          );
          await simulateKeyUpEvent(
            LogicalKeyboardKey.shiftLeft,
            platform: 'linux',
          );
          await tester.pump();
          expect(sent, isEmpty);
          expect(_controller(tester, field).text, 'Hello\npasted\ntext');
        },
      );
    });

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      _test(
        '$name $platform keeps mobile newline and submission behavior',
        (tester) async {
          await _withComposer(
            tester,
            hermes: hermes,
            body: (field, sent) async {
              await tester.enterText(field, 'Hello');
              await _shortcut(tester, field, ime: true);
              expect(sent, isEmpty);
              expect(_controller(tester, field).text, 'Hello\n');
              expect(
                find.byTooltip('Send message (Shift+Enter)'),
                findsNothing,
              );
              if (!hermes) {
                expect(find.byTooltip('Send message'), findsNothing);
              }
              await _shortcut(tester, field, ime: false);
              expect(sent, isEmpty);
              await tester.testTextInput.receiveAction(TextInputAction.done);
              await tester.pump();
              expect(sent, ['Hello']);
            },
          );
        },
        platform: platform,
      );
    }
  }

  for (final ime in [false, true]) {
    _test('ordinary loading input refuses ${ime ? 'IM' : 'key'} send', (
      tester,
    ) async {
      await _withComposer(
        tester,
        hermes: false,
        loading: true,
        body: (field, sent) async {
          await tester.enterText(field, 'Keep draft');
          await _shortcut(tester, field, ime: ime);
          expect(sent, isEmpty);
          expect(_controller(tester, field).text, 'Keep draft');
        },
      );
    });

    _test('ordinary attachment-only draft sends via ${ime ? 'IM' : 'key'}', (
      tester,
    ) async {
      await _withComposer(
        tester,
        hermes: false,
        body: (field, sent) async {
          await tester.tap(field);
          final container = ProviderScope.containerOf(tester.element(field));
          container
              .read(pendingPasteAttachmentsProvider(_owner).notifier)
              .state = [
            PickedAttachment(
              path: '/synthetic/shortcut.txt',
              name: 'shortcut.txt',
              size: 3,
              mimeType: 'text/plain',
              type: AttachmentType.document,
            ),
          ];
          await tester.pump();
          await _shortcut(tester, field, ime: ime);
          expect(sent, ['']);
        },
      );
    });
  }
}
