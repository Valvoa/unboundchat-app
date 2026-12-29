// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_unread_reader_provider.dart';
import 'package:unboundchat/features/chat/domain/conversation_read_boundary.dart';
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageRole, MessageStatus;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/system_prompt_provider.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

class _ClipboardProbe {
  int files = 0;
  int images = 0;
  bool hasText = false;
  Completer<List<String>>? pendingFiles;
}

class _WindowsClipboardProbe extends ChatClipboardController {
  _WindowsClipboardProbe(super.ref, this.probe);
  final _ClipboardProbe probe;

  @override
  List<String> getWindowsFilePathsFromClipboard() {
    probe.files++;
    return [];
  }

  @override
  Future<bool> hasPlainText() async => probe.hasText;
}

class _HeldConversationRepository extends ConversationRepositoryImpl {
  _HeldConversationRepository(super.db);
  final lookup = Completer<Conversation?>();
  final defaultPrompt = Completer<SystemPrompt?>();
  int readMarks = 0;
  bool failReadMark = false;

  @override
  Future<Conversation?> getConversation(int id) => lookup.future;

  @override
  Future<void> markAsRead(int id, {DateTime? readThrough}) async {
    readMarks++;
    if (failReadMark) throw StateError('synthetic read failure');
    await super.markAsRead(id, readThrough: readThrough);
  }

  @override
  Future<void> markReadExact(
    int id,
    ConversationReadBoundary boundary,
    DateTime legacyReadThrough,
  ) async {
    readMarks++;
    if (failReadMark) throw StateError('synthetic read failure');
    await super.markReadExact(id, boundary, legacyReadThrough);
  }

  // Opening a chat takes the local-first path, so count it the same way.
  @override
  Future<void> markReadLocalFirst(int id, {DateTime? readThrough}) async {
    readMarks++;
    if (failReadMark) throw StateError('synthetic read failure');
    await super.markReadLocalFirst(id, readThrough: readThrough);
  }
}

Future<void> _chord(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}

Future<void> _withChat(
  WidgetTester tester, {
  bool existing = false,
  bool selectInitialModel = true,
  bool holdDefaultPrompt = false,
  required Future<void> Function(
    ProviderContainer container,
    _ClipboardProbe clipboard,
    _HeldConversationRepository repository,
    Conversation conversation,
    void Function(bool locked) setLock,
    NavigatorState navigator,
  )
  body,
}) async {
  final (:overrides, :db) = createTestOverrides();
  final repository = _HeldConversationRepository(db);
  final conversation = await insertTestConversation(
    db,
    title: 'Synthetic held conversation',
    modelId: testModelGpt4o.id,
    providerId: testModelGpt4o.provider.name,
  );
  // An open chat marks read only what its transcript shows, so an existing
  // chat carries a settled reply for the read mark to cover.
  if (existing) {
    await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Synthetic reply',
      role: MessageRole.assistant,
    );
  }
  final clipboard = _ClipboardProbe();
  const channel = MethodChannel('pasteboard');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'files') {
          clipboard.files++;
          final pending = clipboard.pendingFiles;
          return pending == null ? <String>[] : pending.future;
        }
        if (call.method == 'image') clipboard.images++;
        return null;
      });
  var locked = false;
  late StateSetter updateLock;
  try {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides().where(
            (override) =>
                !holdDefaultPrompt ||
                override.origin != defaultSystemPromptProvider,
          ),
          conversationRepositoryProvider.overrideWithValue(repository),
          if (holdDefaultPrompt)
            defaultSystemPromptProvider.overrideWith(
              (_) => repository.defaultPrompt.future,
            ),
          chatClipboardControllerProvider.overrideWith(
            (ref) => _WindowsClipboardProbe(ref, clipboard),
          ),
          if (existing)
            liveConversationProvider(
              conversation.id,
            ).overrideWith((_) => Stream.value(conversation)),
          if (existing)
            messagesProvider(
              conversation.id,
            ).overrideWith((_) => Stream.value(const <Message>[])),
        ],
        child: StatefulBuilder(
          builder: (context, setState) {
            updateLock = setState;
            return LockOverlay(
              locked: locked,
              lock: (_) => const Scaffold(
                body: TextField(key: ValueKey('synthetic-lock-input')),
              ),
              child: ChatScreen(
                conversationId: existing ? conversation.id : null,
              ),
            );
          },
        ),
      ),
    );
    if (selectInitialModel) {
      ProviderScope.containerOf(
            tester.element(find.byType(ChatScreen)),
          ).read(selectedModelKeyProvider.notifier).state =
          testModelGpt4o.uniqueKey;
    }
    for (var frame = 0; frame < 5; frame++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final element = tester.element(find.byType(ChatScreen));
    await body(
      ProviderScope.containerOf(element),
      clipboard,
      repository,
      conversation,
      (value) => updateLock(() => locked = value),
      Navigator.of(element),
    );
  } finally {
    if (!repository.lookup.isCompleted) repository.lookup.complete(null);
    if (!repository.defaultPrompt.isCompleted) {
      repository.defaultPrompt.complete(null);
    }
    final pending = clipboard.pendingFiles;
    if (pending != null && !pending.isCompleted) pending.complete([]);
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await db.close();
  }
}

Future<void> _focusComposer(WidgetTester tester) async {
  await tester.tap(
    find
        .descendant(
          of: find.byType(ChatInput),
          matching: find.byType(TextField),
        )
        .first,
  );
  await tester.pump();
}

SystemPrompt _persona(String name, String modelKey) => SystemPrompt(
  id: name == 'synthetic default' ? 81 : 82,
  name: name,
  content: 'Synthetic persona fixture',
  defaultModelKey: modelKey,
  isDefault: false,
  isBuiltIn: false,
  createdAt: DateTime(2026, 10, 1),
  updatedAt: DateTime(2026, 10, 1),
  localRevision: 1,
  pendingSync: false,
  isDeleted: false,
);

void main() {
  setUp(() async {
    await initTestPreferences();
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
  });
  tearDown(() => AppLayoutClass.debugOverride = null);

  testWidgets('visible focused composer admits native clipboard lookup', (
    tester,
  ) async {
    await _withChat(
      tester,
      body: (_, clip, _, _, _, _) async {
        await _focusComposer(tester);
        await _chord(tester, LogicalKeyboardKey.keyV);
        await tester.pump();
        expect(clip.files, 1);
        expect(clip.images, 1);
      },
    );
  });

  testWidgets('clipboard text with a bitmap pastes no image attachment', (
    tester,
  ) async {
    await _withChat(
      tester,
      body: (_, clip, _, _, _, _) async {
        clip.hasText = true;
        await _focusComposer(tester);
        await _chord(tester, LogicalKeyboardKey.keyV);
        await tester.pump();
        expect(clip.files, 1);
        expect(clip.images, 0);
      },
    );
  });

  testWidgets(
    'covered route shortcuts cannot read clipboard or open chat search',
    (tester) async {
      await _withChat(
        tester,
        body: (_, clip, _, _, _, nav) async {
          await _focusComposer(tester);
          unawaited(
            nav.push<void>(
              MaterialPageRoute(
                builder: (_) => const Scaffold(
                  body: TextField(key: ValueKey('other-input')),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('other-input')));
          await _chord(tester, LogicalKeyboardKey.keyV);
          await _chord(tester, LogicalKeyboardKey.keyF);
          expect(clip.files, 0);
          expect(clip.images, 0);
          nav.pop();
          await tester.pumpAndSettle();
          expect(find.byType(ConversationSearchBar), findsNothing);
        },
      );
    },
  );

  testWidgets(
    'lock cover shortcuts cannot read clipboard or open chat search',
    (tester) async {
      await _withChat(
        tester,
        body: (_, clip, _, _, setLock, _) async {
          await _focusComposer(tester);
          setLock(true);
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('synthetic-lock-input')));
          await _chord(tester, LogicalKeyboardKey.keyV);
          await _chord(tester, LogicalKeyboardKey.keyF);
          expect(clip.files, 0);
          expect(clip.images, 0);
          setLock(false);
          await tester.pump();
          expect(find.byType(ConversationSearchBar), findsNothing);
        },
      );
    },
  );

  for (final retire in ['route', 'route ABA', 'lock ABA', 'identity ABA']) {
    testWidgets('pending clipboard lookup cannot continue after $retire', (
      tester,
    ) async {
      await _withChat(
        tester,
        body: (container, clip, _, _, setLock, nav) async {
          clip.pendingFiles = Completer<List<String>>();
          await _focusComposer(tester);
          await _chord(tester, LogicalKeyboardKey.keyV);
          expect(clip.files, 1);
          if (retire == 'route' || retire == 'route ABA') {
            unawaited(
              nav.push<void>(
                MaterialPageRoute(
                  builder: (_) => const Scaffold(body: Text('other route')),
                ),
              ),
            );
            await tester.pumpAndSettle();
            if (retire == 'route ABA') {
              nav.pop();
              await tester.pumpAndSettle();
            }
          } else if (retire == 'lock ABA') {
            setLock(true);
            await tester.pump();
            setLock(false);
            await tester.pump();
          } else {
            final identity = container.read(localDataIdentityProvider.notifier);
            identity.setForTesting(
              LocalDataIdentity.authenticated('synthetic-other'),
            );
            await tester.pump();
            identity.setForTesting(const LocalDataIdentity.guest());
            await tester.pump();
          }
          clip.pendingFiles!.complete([]);
          await tester.pump();
          await tester.pump();
          expect(clip.images, 0);
        },
      );
    });
  }

  testWidgets(
    'partition close joins native clipboard work and stops follow-ups',
    (tester) async {
      await _withChat(
        tester,
        body: (container, clip, _, _, _, _) async {
          clip.pendingFiles = Completer<List<String>>();
          await _focusComposer(tester);
          await _chord(tester, LogicalKeyboardKey.keyV);
          expect(clip.files, 1);
          var closed = false;
          final closing = container
              .read(localDataWorkAdmissionBarrierProvider)
              .closeAndWait()
              .then((_) => closed = true);
          await tester.pump();
          expect(
            closed,
            isFalse,
            reason: 'Actual plugin work still owns its lease',
          );
          clip.pendingFiles!.complete([]);
          await tester.pump();
          await tester.pump();
          expect(closed, isTrue);
          expect(
            clip.images,
            0,
            reason: 'Closure revoked further native reads',
          );
          await closing;
        },
      );
    },
  );

  testWidgets(
    'current existing lookup selects the saved model and marks read',
    (tester) async {
      await _withChat(
        tester,
        existing: true,
        selectInitialModel: false,
        body: (container, _, repo, row, _, _) async {
          expect(container.read(selectedModelKeyProvider), isNull);
          repo.lookup.complete(row);
          await tester.pump();
          await tester.pump();
          expect(
            container.read(selectedModelKeyProvider),
            testModelGpt4o.uniqueKey,
          );
          expect(repo.readMarks, 1);
        },
      );
    },
  );

  testWidgets('same-second local follow-up waits for read admission', (
    tester,
  ) async {
    await _withChat(
      tester,
      existing: true,
      body: (container, _, repo, row, setLock, _) async {
        repo.lookup.complete(row);
        await tester.pumpAndSettle();
        final db = container.read(databaseProvider);
        final first = await db.select(db.messages).getSingle();
        final initial = await db.select(db.conversationReadCursors).getSingle();
        expect(initial.messageId, first.id);
        setLock(true);
        await tester.pump();
        final next = await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: row.id,
                content: 'Synthetic same-second follow-up',
                status: MessageStatus.sent,
                role: MessageRole.assistant,
                createdAt: Value(first.createdAt),
              ),
            );
        await tester.pumpAndSettle();
        Future<Set<int>> unread() => container
            .read(conversationUnreadReaderProvider)
            .watchUnseenLocalConversationIds()
            .first;
        expect(await unread(), {row.id});
        expect(
          (await db.select(db.conversationReadCursors).getSingle()).messageId,
          first.id,
        );
        setLock(false);
        await tester.pumpAndSettle();
        expect(await unread(), isEmpty);
        expect(
          (await db.select(db.conversationReadCursors).getSingle()).messageId,
          next,
        );
      },
    );
  });

  testWidgets('explicit model choice ABA defeats an older saved-model lookup', (
    tester,
  ) async {
    await _withChat(
      tester,
      existing: true,
      body: (container, _, repo, row, _, _) async {
        final selected = container.read(selectedModelKeyProvider.notifier);
        selected.state = testModelClaude35.uniqueKey;
        selected.state = testModelGpt4o.uniqueKey;
        final differentSavedModel = row.copyWith(
          modelId: const Value('synthetic-stale-model'),
        );
        repo.lookup.complete(differentSavedModel);
        await tester.pump();
        await tester.pump();
        expect(selected.state, testModelGpt4o.uniqueKey);
        expect(repo.readMarks, 1);
      },
    );
  });

  for (final failure in ['lookup', 'read mark']) {
    testWidgets('existing model initialization handles $failure failure', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await _withChat(
        tester,
        existing: true,
        body: (container, _, repo, row, _, _) async {
          if (failure == 'lookup') {
            repo.lookup.completeError(StateError('synthetic lookup failure'));
          } else {
            repo.failReadMark = true;
            repo.lookup.complete(row);
          }
          await tester.pump();
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(repo.readMarks, failure == 'lookup' ? 0 : 1);
          if (failure == 'read mark') {
            expect(logs.join(), contains('chat.mark_conversation_read.failed'));
          }
          expect(
            container.read(selectedModelKeyProvider),
            testModelGpt4o.uniqueKey,
          );
        },
      );
    });
  }

  for (final explicitPersona in [false, true]) {
    testWidgets(
      'held default persona respects explicit choice=$explicitPersona',
      (tester) async {
        await _withChat(
          tester,
          selectInitialModel: false,
          holdDefaultPrompt: true,
          body: (container, _, repo, _, _, _) async {
            final defaultPersona = _persona(
              'synthetic default',
              testModelClaude35.uniqueKey,
            );
            final choice = _persona(
              'synthetic chosen',
              testModelGpt4o.uniqueKey,
            );
            if (explicitPersona) {
              container.read(pendingSystemPromptProvider.notifier).state =
                  choice;
            }
            repo.defaultPrompt.complete(defaultPersona);
            await tester.pump();
            await tester.pump();
            expect(
              container.read(pendingSystemPromptProvider),
              explicitPersona ? choice : defaultPersona,
            );
            expect(
              container.read(selectedModelKeyProvider),
              explicitPersona ? isNull : testModelClaude35.uniqueKey,
            );
          },
        );
      },
    );
  }

  testWidgets(
    'held existing model lookup preserves a later explicit selection',
    (tester) async {
      await _withChat(
        tester,
        existing: true,
        body: (container, _, repo, row, _, _) async {
          final selected = container.read(selectedModelKeyProvider.notifier);
          selected.state = testModelClaude35.uniqueKey;
          repo.lookup.complete(row);
          await tester.pump();
          await tester.pump();
          expect(selected.state, testModelClaude35.uniqueKey);
          expect(repo.readMarks, 1);
        },
      );
    },
  );

  for (final retire in [
    'unmount',
    'route',
    'route ABA',
    'lock ABA',
    'identity ABA',
  ]) {
    testWidgets(
      'held model lookup loses read and selection authority after $retire',
      (tester) async {
        await _withChat(
          tester,
          existing: true,
          body: (container, _, repo, row, setLock, nav) async {
            container.read(selectedModelKeyProvider.notifier).state =
                testModelClaude35.uniqueKey;
            if (retire == 'unmount') {
              unawaited(
                nav.pushReplacement<void, void>(
                  MaterialPageRoute(
                    builder: (_) => const Scaffold(body: Text('replacement')),
                  ),
                ),
              );
              await tester.pumpAndSettle();
            } else if (retire == 'route' || retire == 'route ABA') {
              unawaited(
                nav.push<void>(
                  MaterialPageRoute(
                    builder: (_) => const Scaffold(body: Text('other route')),
                  ),
                ),
              );
              await tester.pumpAndSettle();
              if (retire == 'route ABA') {
                nav.pop();
                await tester.pumpAndSettle();
              }
            } else if (retire == 'lock ABA') {
              setLock(true);
              await tester.pump();
              setLock(false);
              await tester.pump();
            } else {
              final identity = container.read(
                localDataIdentityProvider.notifier,
              );
              identity.setForTesting(
                LocalDataIdentity.authenticated('synthetic-other'),
              );
              await tester.pump();
              identity.setForTesting(const LocalDataIdentity.guest());
              await tester.pump();
              container.read(selectedModelKeyProvider.notifier).state =
                  testModelClaude35.uniqueKey;
            }
            repo.lookup.complete(row);
            await tester.pump();
            await tester.pump();
            expect(tester.takeException(), isNull);
            expect(
              container.read(selectedModelKeyProvider),
              testModelClaude35.uniqueKey,
            );
            expect(repo.readMarks, 0);
          },
        );
      },
    );
  }
}
