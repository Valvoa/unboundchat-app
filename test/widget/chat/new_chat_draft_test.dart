// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/chat/data/providers/draft_provider.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/shared/widgets/composer/media_draft_tray.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import 'helpers/new_chat_targets_fixture.dart';

Finder get _field => find.byKey(const ValueKey(ScenarioKeys.chatInput));

String _text(WidgetTester tester) =>
    tester.widget<TextField>(_field).controller!.text;

typedef _OpenChat =
    void Function({bool visible, int? projectId, int? conversationId});

Future<void> _withChats(
  WidgetTester tester,
  Future<void> Function(
    _OpenChat open,
    FakeAgentRuntimeFacade facade,
    int existingId,
  )
  body, {
  Future<bool> Function()? send,
}) async {
  final (:overrides, :db) = createTestOverrides(models: [testModelClaude35]);
  final facade = FakeAgentRuntimeFacade();
  var showingChat = true;
  int? selectedProject;
  int? selectedConversation;
  late StateSetter change;
  try {
    final existing = await insertTestConversation(
      db,
      modelId: testModelClaude35.id,
      providerId: testModelClaude35.provider.name,
    );
    await insertTestProject(db);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(),
          selectedModelKeyProvider.overrideWithBuild(
            (_, notifier) => testModelClaude35.uniqueKey,
          ),
          agentRuntimeFacadeProvider.overrideWithValue(facade),
          liveConversationProvider(
            existing.id,
          ).overrideWith((_) => Stream.value(existing)),
          messagesProvider(existing.id).overrideWith((_) => Stream.value([])),
        ],
        child: StatefulBuilder(
          builder: (_, setState) {
            change = setState;
            if (!showingChat) {
              return const Scaffold(body: SizedBox.shrink());
            }
            return send == null
                ? ChatScreen(
                    initialProjectId: selectedProject,
                    conversationId: selectedConversation,
                  )
                : Scaffold(
                    body: ChatInput(
                      draftProjectId: selectedProject,
                      onSend: (_, _, {onAccepted}) => send(),
                    ),
                  );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await body(
      ({bool visible = true, int? projectId, int? conversationId}) {
        change(() {
          // Keep the same screen state when only the project changes, as the
          // desktop workspace does when switching its project filter.
          showingChat = visible;
          selectedProject = projectId;
          selectedConversation = conversationId;
        });
      },
      facade,
      existing.id,
    );
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    await facade.dispose();
    await db.close();
  }
}

/// Turns long agent text into one staged file, as the vault import does, or
/// stages one picked file.
final class _TextFilePicker implements HermesMediaPickerPort {
  @override
  Future<void> importBytesAndUse({
    required Uint8List bytes,
    required String name,
    required String mimeType,
    required HermesMediaKind kind,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
  }) async {
    if (!isCurrent()) return;
    await use(
      HermesStoredMedia(
        version: const HermesMediaAssetVersion(
          '22222222-2222-4222-8222-222222222222',
          1,
        ),
        direction: HermesMessageDirection.outbound,
        kind: kind,
        mimeType: mimeType,
        displayName: name,
        state: HermesMediaAssetState.ready,
        size: bytes.length,
        sha256: null,
        ciphertextSize: null,
        ciphertextSha256: null,
      ),
    );
  }

  /// Stages one picked text file, as the vault picker does.
  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport)? onReport,
  }) async {
    if (!isCurrent()) return;
    onReport?.call(const HermesMediaPickReport(accepted: 1, rejected: 0));
    await use(
      const HermesStoredMedia(
        version: HermesMediaAssetVersion(
          '33333333-3333-4333-8333-333333333333',
          1,
        ),
        direction: HermesMessageDirection.outbound,
        kind: HermesMediaKind.document,
        mimeType: 'text/plain',
        displayName: 'notes.txt',
        state: HermesMediaAssetState.ready,
        size: 3,
        sha256: null,
        ciphertextSize: null,
        ciphertextSha256: null,
      ),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Hands over one recorded voice note as soon as a take starts.
final class _VoiceRecorder implements HermesVoiceRecorderPort {
  @override
  Future<void> record({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required void Function(HermesVoiceState) onState,
    required Future<void> Function(HermesStoredMedia) use,
    void Function()? onMaxDuration,
  }) async {
    if (!isCurrent()) return;
    await use(
      const HermesStoredMedia(
        version: HermesMediaAssetVersion(
          '44444444-4444-4444-8444-444444444444',
          1,
        ),
        direction: HermesMessageDirection.outbound,
        kind: HermesMediaKind.voice,
        mimeType: 'audio/wav',
        displayName: 'voice.wav',
        state: HermesMediaAssetState.ready,
        size: 48,
        sha256: null,
        ciphertextSize: null,
        ciphertextSha256: null,
      ),
    );
  }

  @override
  Future<bool> hasPermission() async => true;
  @override
  Stream<double> get amplitudeChanges => const Stream<double>.empty();
  @override
  void cancel() {}
  @override
  void stop() {}
}

void main() {
  setUp(() async {
    await initTestPreferences(values: {'helper_transcription_enabled': false});
  });

  testWidgets(
    'a new chat keeps its typed text when the target switches from a model to an agent',
    (tester) async {
      await withNewChatTargets(tester, (t) async {
        await tester.enterText(modelField, 'Draft for the agent');
        t.go(toAgent);
        await tester.pumpAndSettle();
        expect(agentText(tester), 'Draft for the agent');
        await tester.pump(const Duration(seconds: 1));
        expect(await storedNewChatDraft(), 'Draft for the agent');
        expect(
          t.logs,
          contains(
            allOf(
              contains('event=chat.agent_composer.started'),
              contains('draftCarried=true'),
            ),
          ),
        );
        expect(t.logs.join(), isNot(contains('Draft for the agent')));
      });
    },
  );

  testWidgets(
    'switching back from an agent to a model keeps the agent text, not the older model text',
    (tester) async {
      await withNewChatTargets(tester, (t) async {
        await tester.enterText(modelField, 'older model text');
        t.go(toAgent);
        await tester.pumpAndSettle();
        await tester.enterText(agentField, 'newer agent text');
        t.go(toModel);
        await tester.pumpAndSettle();
        expect(modelText(tester), 'newer agent text');
        await tester.pump(const Duration(seconds: 1));
        expect(await storedNewChatDraft(), 'newer agent text');
        expect(t.logs.join(), isNot(contains('newer agent text')));
      });
    },
  );

  testWidgets('the text moves to the other target, a staged file does not', (
    tester,
  ) async {
    await withNewChatTargets(tester, (t) async {
      t.go(toAgent);
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(HermesChatInput)),
      )!;
      await tester.tap(find.byTooltip(l10n.attachFile));
      await tester.pumpAndSettle();
      List<Object> staged() =>
          tester.widget<MediaDraftTray>(find.byType(MediaDraftTray)).drafts;
      expect(staged(), hasLength(1));
      await tester.enterText(agentField, 'Text with a file');
      await tester.pump();
      t.go(toModel);
      await tester.pumpAndSettle();
      expect(modelText(tester), 'Text with a file');
      expect(find.byType(MediaDraftTray), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      expect(await storedNewChatDraft(), 'Text with a file');
      t.go(toAgent);
      await tester.pumpAndSettle();
      expect(agentText(tester), 'Text with a file');
      // The route change cancelled the staged file; the text came along.
      expect(staged(), isEmpty);
    }, picker: _TextFilePicker());
  });

  testWidgets(
    'a voice note sent from an agent new chat is no draft: the text typed '
    'before it moves on',
    (tester) async {
      await withNewChatTargets(
        tester,
        (t) async {
          await tester.enterText(modelField, 'Typed before the voice note');
          await tester.pump();
          t.go(toAgent);
          await tester.pumpAndSettle();
          expect(agentText(tester), 'Typed before the voice note');
          // A voice note needs an empty field, so the person clears it, and a
          // stored text the field never showed lands in the slot meanwhile.
          await tester.enterText(agentField, '');
          await tester.pump();
          ProviderScope.containerOf(
            tester.element(agentField),
          ).read(draftProvider.notifier).updateDraft(null, 'Stored elsewhere');
          await tester.longPress(find.byTooltip('Record voice'));
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 1));
          expect(await storedNewChatDraft(), 'Stored elsewhere');
          t.go(toModel);
          await tester.pumpAndSettle();
          expect(modelText(tester), 'Stored elsewhere');
        },
        sendDraft: (_, _, _, asset, text, _) async {
          expect(asset?.kind, HermesMediaKind.voice);
          expect(text, isEmpty);
          return 42;
        },
        voiceRecorder: _VoiceRecorder(),
      );
    },
  );

  testWidgets('an accepted first agent message clears the new-chat draft', (
    tester,
  ) async {
    final started = <String>[];
    await withNewChatTargets(
      tester,
      (t) async {
        await tester.enterText(modelField, 'First agent message');
        t.go(toAgent);
        await tester.pumpAndSettle();
        expect(agentText(tester), 'First agent message');
        await tester.tap(agentSend);
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 1));
        expect(started, ['First agent message']);
        expect(find.text('Chat 99'), findsOneWidget);
        expect(await storedNewChatDraft(), isNull);
        t.go(toModel);
        await tester.pumpAndSettle();
        expect(modelText(tester), isEmpty);
        t.go(toAgent);
        await tester.pumpAndSettle();
        expect(agentText(tester), isEmpty);
        expect(t.logs.join(), contains('event=chat.agent_creation.ok'));
        expect(t.logs.join(), isNot(contains('First agent message')));
      },
      start: (_, text) async {
        started.add(text);
        return 99;
      },
    );
  });

  for (final fail in [false, true]) {
    testWidgets('typing during the first agent send: fail=$fail', (
      tester,
    ) async {
      final saved = Completer<int>();
      await withNewChatTargets(tester, (t) async {
        t.go(toAgent);
        await tester.pumpAndSettle();
        await tester.enterText(agentField, 'Sent once');
        await tester.pump();
        await tester.tap(agentSend);
        await tester.pump();
        // The field stays editable, so the keyboard stays open.
        expect(tester.widget<TextField>(agentField).enabled, isTrue);
        expect(agentText(tester), 'Sent once');
        await tester.enterText(agentField, 'Sent once, then more');
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        // The text being sent and the edit are in no slot meanwhile.
        expect(await storedNewChatDraft(), isNull);
        fail
            ? saved.completeError(StateError('agent_unreachable'))
            : saved.complete(99);
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 1));
        if (fail) {
          expect(agentText(tester), 'Sent once, then more');
          expect(await storedNewChatDraft(), 'Sent once, then more');
        } else {
          expect(find.text('Chat 99'), findsOneWidget);
          expect(await storedNewChatDraft(), isNull);
        }
        t.go(toModel);
        await tester.pumpAndSettle();
        expect(modelText(tester), fail ? 'Sent once, then more' : isEmpty);
        expect(t.logs.join(), isNot(contains('Sent once')));
      }, start: (_, _) => saved.future);
    });
  }

  testWidgets(
    'long agent text that fails to send as a file stays for the next target',
    (tester) async {
      final longText = List.filled(4200, 'a').join();
      await withNewChatTargets(
        tester,
        (t) async {
          t.go(toAgent);
          await tester.pumpAndSettle();
          await tester.enterText(agentField, longText);
          await tester.pump();
          await tester.tap(agentSend);
          await tester.pumpAndSettle();
          // The composer turned the text into a staged file and emptied
          // itself; the refused send keeps the person's text.
          expect(agentText(tester), isEmpty);
          expect(t.logs.join(), contains('event=chat.agent_creation.failed'));
          t.go(toModel);
          await tester.pumpAndSettle();
          expect(modelText(tester), longText);
          expect(t.logs.join(), isNot(contains(longText)));
        },
        picker: _TextFilePicker(),
        sendDraft: (_, _, _, _, _, _) async =>
            throw StateError('conversation_threads_unavailable'),
      );
    },
  );

  for (final closeTo in ['home', 'model new chat']) {
    testWidgets(
      'a first agent message accepted after its screen closed clears the draft: $closeTo',
      (tester) async {
        final saved = Completer<int>();
        await withNewChatTargets(tester, (t) async {
          await tester.enterText(modelField, 'Sent, then closed');
          t.go(toAgent);
          await tester.pumpAndSettle();
          await tester.tap(agentSend);
          await tester.pump();
          if (closeTo == 'home') {
            t.go('/');
            await tester.pumpAndSettle();
            saved.complete(99);
            await tester.pumpAndSettle();
            t.go(toModel);
            await tester.pumpAndSettle();
          } else {
            t.go(toModel);
            await tester.pumpAndSettle();
            // Not settled yet: the text belongs to the send, so the model
            // composer cannot send it a second time.
            expect(modelText(tester), isEmpty);
            saved.complete(99);
            await tester.pumpAndSettle();
          }
          expect(modelText(tester), isEmpty);
          expect(find.text('Chat 99'), findsNothing);
          expect(t.logs.join(), contains('event=chat.agent_creation.ok'));
        }, start: (_, _) => saved.future);
      },
    );
  }

  testWidgets(
    'a first agent message being sent is in no reopened composer, so it cannot go twice',
    (tester) async {
      final saved = Completer<int>();
      final started = <String>[];
      await withNewChatTargets(
        tester,
        (t) async {
          t.go(toAgent);
          await tester.pumpAndSettle();
          await tester.enterText(agentField, 'Send me once');
          await tester.pump();
          await tester.tap(agentSend);
          await tester.pump();
          t.go('/');
          await tester.pumpAndSettle();
          t.go(toAgent);
          await tester.pumpAndSettle();
          expect(agentText(tester), isEmpty);
          await tester.tap(agentSend, warnIfMissed: false);
          await tester.pump();
          saved.complete(99);
          await tester.pumpAndSettle();
          expect(agentText(tester), isEmpty);
          t.go(toModel);
          await tester.pumpAndSettle();
          expect(modelText(tester), isEmpty);
          expect(started, ['Send me once']);
          expect(t.logs.join(), contains('event=chat.agent_creation.ok'));
          expect(t.logs.join(), isNot(contains('Send me once')));
        },
        start: (_, text) {
          started.add(text);
          return saved.future;
        },
      );
    },
  );

  for (final failWhile in ['reopened', 'away']) {
    testWidgets(
      'a failed first agent message comes back for the next new chat: $failWhile',
      (tester) async {
        final saved = Completer<int>();
        await withNewChatTargets(tester, (t) async {
          t.go(toAgent);
          await tester.pumpAndSettle();
          await tester.enterText(agentField, 'Try me again');
          await tester.pump();
          await tester.tap(agentSend);
          await tester.pump();
          if (failWhile == 'reopened') {
            t.go('/');
            await tester.pumpAndSettle();
            t.go(toAgent);
            await tester.pumpAndSettle();
            expect(agentText(tester), isEmpty);
          } else {
            t.go(toModel);
            await tester.pumpAndSettle();
            expect(modelText(tester), isEmpty);
            t.go('/');
            await tester.pumpAndSettle();
          }
          saved.completeError(StateError('agent_unreachable'));
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 1));
          // An agent screen opened during the send leaves the slot alone.
          if (failWhile == 'reopened') expect(agentText(tester), isEmpty);
          expect(await storedNewChatDraft(), 'Try me again');
          t.go(toModel);
          await tester.pumpAndSettle();
          expect(modelText(tester), 'Try me again');
          t.go(toAgent);
          await tester.pumpAndSettle();
          expect(agentText(tester), 'Try me again');
          expect(t.logs.join(), contains('event=chat.agent_creation.failed'));
          expect(t.logs.join(), isNot(contains('Try me again')));
        }, start: (_, _) => saved.future);
      },
    );
  }

  testWidgets(
    'a layout flip during a first media send does not post the caption again',
    (tester) async {
      final saved = Completer<int>();
      final sends = <(int?, String)>[];
      await withNewChatTargets(
        tester,
        (t) async {
          t.go(toAgent);
          await tester.pumpAndSettle();
          final l10n = AppLocalizations.of(
            tester.element(find.byType(HermesChatInput)),
          )!;
          await tester.tap(find.byTooltip(l10n.attachFile));
          await tester.pumpAndSettle();
          await tester.enterText(agentField, 'Photo caption');
          await tester.pump();
          await tester.tap(agentSend);
          await tester.pump();
          // Crossing the split-layout width remounts the composer mid-send.
          t.split.value = true;
          await tester.pump();
          await tester.pump();
          expect(agentText(tester), isEmpty);
          saved.complete(42);
          await tester.pumpAndSettle();
          expect(agentText(tester), isEmpty);
          await tester.tap(agentSend, warnIfMissed: false);
          await tester.pumpAndSettle();
          expect(sends, [(null, 'Photo caption')]);
          expect(t.logs.join(), isNot(contains('Photo caption')));
        },
        picker: _TextFilePicker(),
        sendDraft: (_, _, id, _, text, _) {
          sends.add((id, text));
          return saved.future;
        },
      );
    },
  );

  testWidgets('a remounted agent composer shows the newest new-chat text', (
    tester,
  ) async {
    await withNewChatTargets(tester, (t) async {
      await tester.enterText(modelField, 'first words');
      t.go(toAgent);
      await tester.pumpAndSettle();
      await tester.enterText(agentField, 'newest words');
      await tester.pump();
      // Crossing the split-layout width swaps the Scaffold for the bare body.
      t.split.value = true;
      await tester.pumpAndSettle();
      expect(agentText(tester), 'newest words');
      t.split.value = false;
      await tester.pumpAndSettle();
      expect(agentText(tester), 'newest words');
    });
  });

  for (final route in [RuntimeRoute.v2Plain, RuntimeRoute.v2Agent]) {
    for (final reject in [false, true]) {
      testWidgets('slow runtime admission: $route, reject=$reject', (
        tester,
      ) async {
        final admission = Completer<RuntimeSendResult>();
        await _withChats(tester, (open, facade, _) async {
          facade.route = route;
          facade.sendResult = (_) => admission.future;
          await tester.enterText(_field, 'A slow saved turn');
          await tester.pump();
          final send = find.byKey(const ValueKey(ScenarioKeys.chatSendButton));
          await tester.tap(send);
          // Finish local storage reads before advancing the fake clock.
          for (var i = 0; i < 50 && facade.sends.isEmpty; i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(facade.sends, hasLength(1));
          await tester.pump(const Duration(seconds: 9));
          expect(find.text(AppLocalizationsEn().failedToSend), findsNothing);
          expect(_text(tester), 'A slow saved turn');
          await tester.tap(send, warnIfMissed: false);
          admission.complete(
            RuntimeSendResult(
              status: reject
                  ? RuntimeSendStatus.serviceUnavailable
                  : RuntimeSendStatus.started,
            ),
          );
          await tester.pumpAndSettle();
          expect(facade.sends, hasLength(1));
          expect(_text(tester), reject ? 'A slow saved turn' : '');
          expect(find.text(AppLocalizationsEn().failedToSend), findsNothing);
          if (reject) {
            expect(
              find.text(
                AppLocalizationsEn().agentUnsupportedModelServiceUnavailable,
              ),
              findsOneWidget,
            );
          }
        });
      });
    }
  }

  testWidgets('unsent new chat survives leaving and reopening immediately', (
    tester,
  ) async {
    await _withChats(tester, (open, _, _) async {
      await tester.enterText(_field, 'Keep these unsent words');
      open(visible: false);
      await tester.pump();
      open();
      await tester.pumpAndSettle();
      expect(_text(tester), 'Keep these unsent words');
    });
  });

  testWidgets('project draft stays separate from plain and other projects', (
    tester,
  ) async {
    await _withChats(tester, (open, _, _) async {
      await tester.enterText(_field, 'Plain new chat');
      open(visible: false);
      await tester.pump();
      open(projectId: 7);
      await tester.pumpAndSettle();
      expect(_text(tester), isEmpty);
      await tester.enterText(_field, 'Project seven');
      open(projectId: 8);
      await tester.pumpAndSettle();
      expect(_text(tester), isEmpty);
      await tester.enterText(_field, 'Project eight');
      open();
      await tester.pumpAndSettle();
      expect(_text(tester), 'Plain new chat');
      open(projectId: 7);
      await tester.pumpAndSettle();
      expect(_text(tester), 'Project seven');
      open(projectId: 8);
      await tester.pumpAndSettle();
      expect(_text(tester), 'Project eight');
    });
  });

  for (final projectId in [null, 1]) {
    testWidgets('first send clears new-chat slot: project=$projectId', (
      tester,
    ) async {
      await _withChats(tester, (open, facade, _) async {
        open(projectId: projectId);
        await tester.pumpAndSettle();
        await tester.enterText(_field, 'Send these words');
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey(ScenarioKeys.chatSendButton)),
        );
        await tester.pumpAndSettle();
        expect(facade.sends, hasLength(1));
        expect(
          tester.widget<ChatInput>(find.byType(ChatInput)).conversationId,
          isNotNull,
        );
        expect(_text(tester), isEmpty);
        open(visible: false);
        await tester.pump();
        open(projectId: projectId);
        await tester.pumpAndSettle();
        expect(_text(tester), isEmpty);
      });
    });
  }

  testWidgets('new and existing chat drafts never replace each other', (
    tester,
  ) async {
    await _withChats(tester, (open, _, existingId) async {
      await tester.enterText(_field, 'Unsent new chat');
      open(conversationId: existingId);
      await tester.pumpAndSettle();
      expect(_text(tester), isEmpty);
      await tester.enterText(_field, 'Existing chat draft');
      open();
      await tester.pumpAndSettle();
      expect(_text(tester), 'Unsent new chat');
      open(conversationId: existingId);
      await tester.pumpAndSettle();
      expect(_text(tester), 'Existing chat draft');
    });
  });

  for (final projectId in [null, 1]) {
    testWidgets('Android Back keeps the unsent draft: project=$projectId', (
      tester,
    ) async {
      await _withChats(tester, (open, _, _) async {
        final navigator = Navigator.of(tester.element(_field));
        open(visible: false);
        await tester.pump();
        void pushChat() => unawaited(
          navigator.push<void>(
            MaterialPageRoute(
              builder: (_) => ChatScreen(initialProjectId: projectId),
            ),
          ),
        );

        pushChat();
        await tester.pumpAndSettle();
        await tester.enterText(_field, 'Keep after Android Back');
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(_field, findsNothing);
        pushChat();
        await tester.pumpAndSettle();
        expect(_text(tester), 'Keep after Android Back');
      });
    });
  }

  testWidgets('late send acceptance keeps newer text after project switches', (
    tester,
  ) async {
    final accepted = Completer<bool>();
    await _withChats(tester, (open, _, _) async {
      open(projectId: 1);
      await tester.pumpAndSettle();
      await tester.enterText(_field, 'First version');
      await tester.enterText(_field, 'Submitted version');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      await tester.pump();
      open(projectId: 2);
      await tester.pump();
      open(projectId: 1);
      await tester.pump();
      await tester.enterText(_field, 'Newer words');
      accepted.complete(true);
      await tester.pumpAndSettle();
      expect(_text(tester), 'Newer words');
      open(visible: false);
      await tester.pump();
      open(projectId: 1);
      await tester.pumpAndSettle();
      expect(_text(tester), 'Newer words');
    }, send: () => accepted.future);
  });
}
