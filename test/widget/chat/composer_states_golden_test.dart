// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_reading_column.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_pills.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/shared/widgets/composer/recording_overlay.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final direction in TextDirection.values) {
        testWidgets(
          'composer states ${brightness.name} ${formFactor.name} ${direction.name}',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            await initTestPreferences();
            final (:overrides, :db) = createTestOverrides(
              models: [testModelClaude35],
            );
            addTearDown(db.close);
            // Each specimen owns a different draft, as three real chats do.
            // Sharing the unsaved-chat key would mirror the edited specimen.
            final idle = await insertTestConversation(db, title: 'Idle');
            final focused = await insertTestConversation(db, title: 'Focused');
            final generating = await insertTestConversation(
              db,
              title: 'Generating',
            );
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              overrides: [
                ...overrides,
                ...streamOverrides(settled: true),
                selectedModelKeyProvider.overrideWithBuild(
                  (_, notifier) => testModelClaude35.uniqueKey,
                ),
              ],
              home: Directionality(
                textDirection: direction,
                child: Scaffold(
                  body: RepaintBoundary(
                    key: const ValueKey('composer-states-golden'),
                    child: Builder(
                      builder: (context) => ColoredBox(
                        color: context.chroma.canvas,
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 800),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const _StateLabel('Idle'),
                                ChatInput(
                                  onSend: _accept,
                                  onSendAudio: _acceptAudio,
                                  conversationId: idle.id,
                                ),
                                const _StateLabel('Focused text'),
                                ChatInput(
                                  onSend: _accept,
                                  conversationId: focused.id,
                                ),
                                const _StateLabel('Generating'),
                                ChatInput(
                                  onSend: _accept,
                                  isLoading: true,
                                  onStop: _noop,
                                  conversationId: generating.id,
                                ),
                                const _StateLabel('Recording'),
                                const SizedBox(
                                  height: 96,
                                  child: ChatReadingColumn.composer(
                                    child: ComposerRecordingOverlay(
                                      amplitude: .7,
                                      elapsed: Duration(seconds: 7),
                                      cancelArmed: false,
                                      slideOffset: 0,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.enterText(
              find.byKey(const ValueKey(ScenarioKeys.chatInput)).at(1),
              'A short message for the model',
            );
            await tester.pump();
            final fields = tester
                .widgetList<EditableText>(find.byType(EditableText))
                .toList();
            expect(fields[0].controller.text, isEmpty);
            expect(fields[1].controller.text, 'A short message for the model');
            expect(fields[2].controller.text, isEmpty);
            expect(find.byType(PillSendButton), findsNWidgets(2));
            final controls = tester.widgetList<PillSendButton>(
              find.byType(PillSendButton),
            );
            expect(controls.where((button) => !button.isLoading), hasLength(1));
            expect(controls.where((button) => button.isLoading), hasLength(1));
            expect(tester.takeException(), isNull);
            await expectLater(
              find.byKey(const ValueKey('composer-states-golden')),
              matchesGoldenFile(
                'goldens/composer_states_${brightness.name}_${direction.name}_${formFactor.name}.png',
              ),
            );
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(milliseconds: 1));
            await tester.runAsync(db.close);
          },
        );
      }
    }
  }
}

class _StateLabel extends StatelessWidget {
  const _StateLabel(this.label);

  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsetsDirectional.only(start: 16, top: 5, bottom: 4),
    child: Align(
      alignment: AlignmentDirectional.centerStart,
      child: Text(label, style: Theme.of(context).textTheme.labelSmall),
    ),
  );
}

Future<bool> _accept(
  String _,
  List<PickedAttachment> _, {
  void Function(int conversationId)? onAccepted,
}) async => true;

Future<bool> _acceptAudio(
  String _,
  List<PickedAttachment> _, {
  void Function(int conversationId)? onAccepted,
}) async => true;

void _noop() {}
