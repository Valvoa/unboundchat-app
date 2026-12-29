// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/test_models.dart';
import 'semantics_geometry.dart';

final _l10n = AppLocalizationsEn();
Finder get _field => find.byKey(const ValueKey(ScenarioKeys.chatInput));
Finder get _action => find.byKey(const ValueKey(ScenarioKeys.chatSendButton));

void main() {
  setUp(() async {
    await initTestPreferences(values: {'helper_transcription_enabled': false});
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  for (final runtime in [false, true]) {
    for (final reduced in [false, true]) {
      a11yTestWidgets(
        'N8 accepted send clears live field semantics and exposes Stop '
        '(runtime=$runtime, reduced=$reduced)',
        (tester) async {
          tester.view.physicalSize = const Size(412, 915);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final (:overrides, :db) = createTestOverrides(
            models: [testModelClaude35],
          );
          addTearDown(db.close);
          final facade = FakeAgentRuntimeFacade();
          addTearDown(facade.dispose);
          final streaming = ValueNotifier(false);
          final reply = ValueNotifier('');
          addTearDown(streaming.dispose);
          addTearDown(reply.dispose);
          final pending = Completer<bool>();
          var sends = 0;
          var stops = 0;
          const conversationId = 42;
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...overrides,
                ...streamOverrides(settled: true),
                selectedModelKeyProvider.overrideWithBuild(
                  (_, notifier) => testModelClaude35.uniqueKey,
                ),
                agentRuntimeFacadeProvider.overrideWithValue(facade),
                runtimeComposerSkillsProvider.overrideWith(
                  (_) => Stream.value(const <RuntimeComposerSkill>[]),
                ),
              ],
              child: MediaQuery(
                data: MediaQueryData(
                  size: const Size(412, 915),
                  disableAnimations: reduced,
                ),
                child: Scaffold(
                  body: Column(
                    children: [
                      Expanded(
                        child: ValueListenableBuilder<String>(
                          valueListenable: reply,
                          builder: (_, value, _) =>
                              Semantics(liveRegion: true, child: Text(value)),
                        ),
                      ),
                      ValueListenableBuilder<bool>(
                        valueListenable: streaming,
                        builder: (_, loading, _) => ChatInput(
                          conversationId: conversationId,
                          isLoading: !runtime && loading,
                          onStop: () => stops++,
                          onSendAudio: (_, _, {onAccepted}) async => true,
                          onSend: (text, _, {onAccepted}) {
                            expect(text, 'Synthetic pre-send draft');
                            sends++;
                            onAccepted?.call(conversationId);
                            if (runtime) {
                              facade.emit(
                                const RuntimeTurnState(
                                  conversationId: conversationId,
                                  active: true,
                                  runSyncId: 'synthetic-stream',
                                ),
                              );
                            } else {
                              streaming.value = true;
                            }
                            return pending.future;
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.enterText(_field, 'Synthetic pre-send draft');
          await tester.pumpAndSettle();
          final editable = find.byType(EditableText);
          final fieldNode = tester.getSemantics(editable);
          expect(
            fieldNode.getSemanticsData().flagsCollection.isTextField,
            isTrue,
          );
          expect(
            fieldNode.getSemanticsData().value,
            'Synthetic pre-send draft',
          );
          expect(
            tester.getSemantics(_action).getSemanticsData().label,
            _l10n.sendMessage,
          );
          final fieldId = fieldNode.id;
          final actionId = tester.getSemantics(_action).id;

          await tester.tap(_action);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 16));
          await tester.pump(const Duration(milliseconds: 16));
          expect(sends, 1);
          expect(pending.isCompleted, isFalse);

          void check(String phase) {
            final field = tester.getSemantics(editable);
            final action = tester.getSemantics(_action);
            expect(field.id, fieldId, reason: 'Keep the mounted field node');
            if (!runtime) {
              expect(
                action.id,
                actionId,
                reason: 'Keep the mounted action node',
              );
            }
            expect(tester.widget<TextField>(_field).controller!.text, isEmpty);
            expect(field.getSemanticsData().value, isEmpty, reason: phase);
            expect(
              action.getSemanticsData().label,
              _l10n.stopGenerating,
              reason: phase,
            );
            expect(find.semantics.byLabel(_l10n.sendMessage), findsNothing);
            expect(find.semantics.byLabel(_l10n.stopGenerating), findsOne);
            expect(
              find.semantics.byValue('Synthetic pre-send draft'),
              findsNothing,
            );
          }

          check('accepted, send future still pending');
          for (var frame = 0; frame < 16; frame++) {
            reply.value = 'Synthetic reply chunk $frame';
            await tester.pump(const Duration(milliseconds: 25));
            check('streaming frame $frame');
          }
          pending.complete(true);
          await tester.pump();
          await tester.pump();
          check('send future completed, stream still active');
          // Use the tree's action, just as a screen reader does.
          tester.semantics.performAction(
            find.semantics.byLabel(_l10n.stopGenerating),
            SemanticsAction.tap,
          );
          await tester.pump();
          if (runtime) {
            expect(facade.stops, [conversationId]);
          } else {
            expect(stops, 1);
          }
          if (runtime) {
            facade.emit(
              const RuntimeTurnState(
                conversationId: conversationId,
                active: false,
              ),
            );
          } else {
            streaming.value = false;
          }
          await tester.pumpAndSettle();
          expect(find.semantics.byLabel(_l10n.stopGenerating), findsNothing);
        },
      );
    }
  }
}
