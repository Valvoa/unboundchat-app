// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/chat/domain/hermes_tool_activity.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_tool_activity_bubble.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    await initTestPreferences();
  });
  const cases = [
    'native_closed_nodraft_single',
    'native_closed_nodraft_multi',
    'native_closed_draft_single',
    'native_closed_draft_multi',
    'native_closed_draft_sending',
    'native_closed_sent',
    'native_closed_send_failed',
    'relay_after_choice',
    'relay_after_text',
    'relay_closed_draft',
    'ack_choice_send_icon',
  ];
  for (final name in cases) {
    for (final brightness in Brightness.values) {
      for (final form in DesignGoldenFormFactor.values) {
        final scaled =
            brightness == Brightness.light &&
            form == DesignGoldenFormFactor.mobile &&
            const [
              'native_closed_draft_single',
              'native_closed_draft_multi',
              'relay_after_choice',
            ].contains(name);
        for (final scale in [1.0, if (scaled) 2.0]) {
          final stem = name == 'ack_choice_send_icon'
              ? 'hermes_$name'
              : 'hermes_clarify_$name';
          final file =
              '${stem}_${brightness.name}_${form.name}${scale == 2 ? '_scale2' : ''}.png';
          testWidgets(file, (tester) async {
            prepareDesignGoldenViewport(tester, form);
            final boundary = GlobalKey();
            final relay = name.startsWith('relay');
            final multi = name.endsWith('multi');
            final draft =
                name.contains('draft') && !name.contains('nodraft') ||
                name.endsWith('sent') ||
                name.endsWith('failed');
            var state = HermesPromptState.open;
            late StateSetter update;
            final held = Completer<bool>();
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: form,
              textScale: scale,
              tickerModeEnabled: true,
              home: Scaffold(
                body: RepaintBoundary(
                  key: boundary,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: StatefulBuilder(
                      builder: (context, setState) {
                        update = setState;
                        if (name == 'ack_choice_send_icon') {
                          return const Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              HermesLifecycleAckLine(
                                ack: HermesLifecycleAck(
                                  kind: HermesLifecycleAckKind.choice,
                                  text: 'Split',
                                ),
                              ),
                              HermesLifecycleAckLine(
                                ack: HermesLifecycleAck(
                                  kind: HermesLifecycleAckKind.approved,
                                  text: 'Approved once',
                                ),
                              ),
                            ],
                          );
                        }
                        return HermesPromptCard(
                          promptLocalMessageId: 1,
                          promptOwner: boundary,
                          prompt: HermesPrompt(
                            body: 'Where should we continue?',
                            promptId: 'abcdef.12345678',
                            kind: HermesPromptKind.clarify,
                            multiSelect: relay ? null : multi,
                            promptVersion: relay ? null : 'a' * 64,
                            options: const [
                              HermesPromptOption(
                                id: 'c0',
                                label: 'Zagreb (Recommended)',
                              ),
                              HermesPromptOption(id: 'c1', label: 'Split'),
                              HermesPromptOption(id: 'other', label: 'Other'),
                            ],
                            state: state,
                            ownerEvidence: HermesPromptOwnerEvidence.matching,
                            selectedOptionId: null,
                          ),
                          onAnswer: (_, _) async =>
                              const HermesPromptAnswerActionResult(
                                state: HermesPromptAnswerActionState.submitted,
                              ),
                          onSendSelectionText: (_) async =>
                              name.endsWith('sending')
                              ? held.future
                              : !name.endsWith('failed'),
                        );
                      },
                    ),
                  ),
                ),
              ),
            );
            final own = find.byKey(const ValueKey('hermes-prompt-own-answer'));
            if (draft || name == 'relay_after_text') {
              await tester.enterText(own, 'Let us continue near the coast.');
              await tester.pump();
              if (multi) {
                await tester.tap(
                  find.byKey(const ValueKey('hermes-prompt-check-c1')),
                );
              }
            }
            if (name.contains('closed')) {
              update(() => state = HermesPromptState.responseWindowClosed);
              await tester.pump();
            }
            if (name == 'relay_after_choice') {
              await tester.tap(
                find.byKey(const ValueKey('hermes-prompt-option-c1')),
              );
            } else if (name == 'relay_after_text') {
              await tester.tap(
                find.byKey(const ValueKey('hermes-prompt-own-send')),
              );
            } else if (name.endsWith('sending') ||
                name.endsWith('sent') ||
                name.endsWith('failed')) {
              final send = find.byKey(
                const ValueKey('hermes-prompt-send-as-new-message'),
              );
              if (send.evaluate().isNotEmpty) await tester.tap(send);
            }
            await tester.pump();
            // The harness normally freezes tickers; these interactive captures
            // need checkbox/label transitions and async results to finish.
            // A busy button animates indefinitely, so pumpAndSettle cannot be used.
            await tester.pump(const Duration(seconds: 1));
            await tester.pump();
            if (name != 'ack_choice_send_icon') {
              for (final option in ['c0', 'c1']) {
                final button = find.byKey(
                  ValueKey('hermes-prompt-option-$option'),
                );
                if (multi) {
                  expect(
                    tester
                        .widget<Checkbox>(
                          find.byType(Checkbox).at(option == 'c0' ? 0 : 1),
                        )
                        .onChanged,
                    isNull,
                  );
                } else {
                  expect(
                    tester.widget<ButtonStyleButton>(button).onPressed,
                    isNull,
                  );
                }
              }
            }
            if (name == 'relay_after_text') {
              expect(
                find.byKey(const ValueKey('hermes-prompt-own-send')),
                findsNothing,
              );
            }
            if (multi && draft) {
              expect(
                tester.widget<Checkbox>(find.byType(Checkbox).at(1)).value,
                isTrue,
              );
            }
            if (name == 'native_closed_draft_sending' ||
                name == 'relay_after_text') {
              expect(tester.widget<TextField>(own).enabled, isFalse);
            }
            const phase = String.fromEnvironment(
              'CLARIFY_CAPTURE_PHASE',
              defaultValue: 'after',
            );
            await tester.runAsync(() async {
              final image = await tester
                  .renderObject<RenderRepaintBoundary>(find.byKey(boundary))
                  .toImage();
              final bytes = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              const captureRoot = String.fromEnvironment(
                'CLARIFY_CAPTURE_ROOT',
                defaultValue: 'build/clarify-shots',
              );
              final dir = Directory('$captureRoot/$phase');
              await dir.create(recursive: true);
              await File(
                '${dir.path}/$file',
              ).writeAsBytes(bytes!.buffer.asUint8List());
              image.dispose();
            });
            if (phase != 'before') {
              await expectLater(
                find.byKey(boundary),
                matchesGoldenFile('goldens/$file'),
              );
            }
            if (!held.isCompleted) held.complete(true);
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          });
        }
      }
    }
  }
  for (final brightness in Brightness.values) {
    testWidgets('clarify single tap ${brightness.name} phone', (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          theme: AppTheme.fromSeed(Colors.blue, brightness),
          child: Scaffold(
            body: RepaintBoundary(
              key: boundary,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: HermesPromptCard(
                  promptLocalMessageId: 1,
                  promptOwner: boundary,
                  prompt: HermesPrompt(
                    body: 'Where should we continue?',
                    promptId: 'abcdef.12345678',
                    kind: HermesPromptKind.clarify,
                    options: const [
                      HermesPromptOption(id: 'c0', label: 'Zagreb'),
                      HermesPromptOption(id: 'c1', label: 'Split'),
                      HermesPromptOption(
                        id: 'other',
                        label: '✏️ Other (type your answer)',
                      ),
                    ],
                    state: HermesPromptState.open,
                    ownerEvidence: HermesPromptOwnerEvidence.matching,
                    selectedOptionId: null,
                  ),
                  onAnswer: (_, _) async =>
                      const HermesPromptAnswerActionResult(
                        state: HermesPromptAnswerActionState.submitted,
                      ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      const phase = String.fromEnvironment(
        'CLARIFY_CAPTURE_PHASE',
        defaultValue: 'after',
      );
      await tester.runAsync(() async {
        final image = await tester
            .renderObject<RenderRepaintBoundary>(find.byKey(boundary))
            .toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory('build/clarify-shots').create(recursive: true);
        await File(
          'build/clarify-shots/${phase}_${brightness.name}_phone.png',
        ).writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
      if (phase != 'before') {
        await expectLater(
          find.byKey(boundary),
          matchesGoldenFile(
            'goldens/hermes_clarify_single_${brightness.name}_phone.png',
          ),
        );
      }
    });
  }
}
