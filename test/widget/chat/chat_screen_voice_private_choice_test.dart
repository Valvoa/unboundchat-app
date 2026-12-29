// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart' show MessageRole;
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachment_preview.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/runtime/recall/session_search_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart'
    show AiTransferPurpose;
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/free_tier/agent_free_tier_provider.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/shared/widgets/composer/hold_to_record_control.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/service_failure_logs.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/voice_wav.dart';

const _word = 'zebra';
const _caption = '$_word caption';
const _failInsert = 'INSERT ON conversations';
const _failSettings = 'UPDATE OF agent_settings ON conversations';

final class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

final class _Picker extends FilePickerPlatform {
  late File file;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) async => FilePickerResult([
    PlatformFile(
      path: file.path,
      name: file.uri.pathSegments.last,
      size: file.lengthSync(),
    ),
  ]);
}

/// Holds the real SQLite write that creates a chat or stores its settings, or
/// the read of the default prompt or of a chat that was just created.
final class _Writes extends QueryInterceptor {
  Completer<void>? creation;
  Completer<void>? settings;
  Completer<void>? defaultPrompt;

  /// Holds each read of one chat once the sender is done creating it.
  Completer<void>? createdChat;
  bool _created = false;
  int creations = 0;
  int settingsWrites = 0;
  int heldPromptReads = 0;
  int heldChatReads = 0;

  Future<void> _reach(String statement) async {
    if (statement.startsWith('INSERT INTO "conversations"')) {
      creations++;
      await creation?.future;
    } else if (statement.startsWith('UPDATE "conversations"') &&
        statement.contains('"agent_settings"')) {
      settingsWrites++;
      await settings?.future;
    } else if (statement.startsWith('SELECT * FROM "system_prompts"') &&
        statement.contains('"is_default"')) {
      _created = createdChat != null;
      if (defaultPrompt case final hold?) {
        heldPromptReads++;
        await hold.future;
      }
    } else if (_created &&
        statement.startsWith('SELECT * FROM "conversations" WHERE "id"')) {
      if (createdChat case final hold?) {
        heldChatReads++;
        await hold.future;
      }
    }
  }

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    await _reach(statement);
    return super.runInsert(executor, statement, args);
  }

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    await _reach(statement);
    return super.runUpdate(executor, statement, args);
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    await _reach(statement);
    return super.runSelect(executor, statement, args);
  }
}

/// The real chat screen over SQLite, private files and a local transcript.
final class _Home {
  _Home(this.tester, this.root, this.db, this.picker, this.writes);

  final WidgetTester tester;
  final Directory root;
  final AppDatabase db;
  final _Picker picker;
  final _Writes writes;
  final runtime = FakeAgentRuntimeFacade();
  final l10n = AppLocalizationsEn();
  late final ProviderContainer container;
  late final List<String> logs;
  int _sources = 0;

  /// Holds free-tier admission while set.
  Completer<bool>? admission;

  Finder get _input => find.byKey(const ValueKey(ScenarioKeys.chatInput));
  String get text => tester.widget<TextField>(_input).controller!.text;
  int get tray => tester
      .widgetList<AttachmentPreview>(find.byType(AttachmentPreview))
      .fold(0, (count, preview) => count + preview.attachments.length);
  bool get privateShown => container.read(runtimePendingPrivateChatProvider);
  set autonomy(AgentAutonomyMode value) =>
      container.read(pendingAgentAutonomyProvider.notifier).state = value;

  Future<void> frames([int count = 8]) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  /// Lets real file work and frames advance until [done].
  Future<void> settle(bool Function() done, String what) async {
    final clock = Stopwatch()..start();
    while (!done()) {
      if (clock.elapsed > const Duration(seconds: 8)) {
        fail('Timed out waiting for $what');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  /// Gives work that should not happen a fair chance to happen.
  Future<void> quiet() async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> failWrites(String when) => db.customStatement(
    'CREATE TRIGGER fail_write BEFORE $when '
    "BEGIN SELECT RAISE(ABORT, 'synthetic write failure'); END",
  );

  Future<void> allowWrites() => db.customStatement('DROP TRIGGER fail_write');

  /// Uses the visible switch in the + sheet.
  Future<void> setPrivate(bool enabled) async {
    expect(privateShown, !enabled);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.chatAddToChatButton)),
    );
    await frames();
    await tester.tap(find.byKey(const ValueKey('runtime-sheet-private-chat')));
    await frames();
    expect(privateShown, enabled);
    Navigator.of(tester.element(find.byType(ChatInput))).pop();
    await frames();
  }

  Future<void> onThenOff() async {
    await setPrivate(true);
    await setPrivate(false);
  }

  Finder get _sheetPrivate =>
      find.byKey(const ValueKey('runtime-sheet-private-chat'));
  Finder get _sheetSwitch =>
      find.descendant(of: _sheetPrivate, matching: find.byType(Switch));
  bool get sheetShowsPrivate => tester.widget<Switch>(_sheetSwitch).value;
  bool get sheetPrivateWorks =>
      tester.widget<Switch>(_sheetSwitch).onChanged != null;

  /// The visible and spoken state of the Private row in the open sheet.
  void expectSheetPrivate({required bool on, required bool works}) {
    expect(sheetShowsPrivate, on);
    expect(sheetPrivateWorks, works);
    expect(
      tester.getSemantics(_sheetPrivate),
      isSemantics(
        hasToggledState: true,
        isToggled: on,
        hasEnabledState: true,
        isEnabled: works,
        hasTapAction: works,
      ),
    );
    if (works) return;
    final opacity = tester.widget<Opacity>(
      find.ancestor(of: _sheetSwitch, matching: find.byType(Opacity)).first,
    );
    expect(opacity.opacity, .5);
  }

  /// Sends with Private as given and the sheet open, then stops at the first
  /// read of the created chat.
  Future<Completer<void>> holdCreatedChatRead(
    Future<void> Function() sendMessage, {
    required bool private,
    Future<void> Function()? beforeChatExists,
  }) async {
    if (private) await setPrivate(true);
    final insert = await openSheetDuringInsert(sendMessage);
    expectSheetPrivate(on: private, works: true);
    await beforeChatExists?.call();
    final read = writes.createdChat = Completer<void>();
    insert.complete();
    await settle(() => writes.heldChatReads > 0, 'the read of the chat');
    await quiet();
    return read;
  }

  /// Touches [target] while a failed read makes a private chat look off, and
  /// ends the touch, [moved] away, after the next read turned the switch on.
  Future<void> failThenHoldTouch(Finder target, {double moved = 0}) async {
    final read = await holdCreatedChatRead(sendText, private: true);
    // Riverpod repeats a read after an exception, not after an error.
    read.completeError(Exception('synthetic read failure'));
    await settle(() => sheetPrivateWorks, 'the unlocked switch');
    expectSheetPrivate(on: false, works: true);
    final press = await tester.startGesture(tester.getCenter(target));
    writes.createdChat = null;
    await settle(() => sheetShowsPrivate, 'the next read');
    await press.moveBy(Offset(0, moved));
    await press.up();
    await quiet();
    expectSheetPrivate(on: true, works: true);
  }

  Future<void> finishCreatedChatRead(Completer<void> read) async {
    writes.createdChat = null;
    read.complete();
    await handoff();
  }

  /// Opens the + sheet and leaves it open.
  Future<void> openSheet() async {
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.chatAddToChatButton)),
    );
    await frames();
  }

  /// Uses the switch of the sheet that is already open.
  Future<void> setPrivateInOpenSheet(bool enabled) async {
    expect(sheetShowsPrivate, !enabled);
    await tester.tap(_sheetPrivate);
    await settle(() => sheetShowsPrivate == enabled, 'the switch');
    await quiet();
  }

  Future<void> pressEnterOnRow() async {
    final title = find.text(l10n.runtimeComposerPrivateChat);
    Focus.of(tester.element(title)).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await quiet();
  }

  Future<void> closeSheet() async {
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await frames();
    expect(_sheetPrivate, findsNothing);
  }

  /// Replaces the chat screen below the open sheet.
  Future<void> replaceScreenBelowSheet() async {
    final chat = tester.element(find.byType(ChatScreen));
    Navigator.of(chat).replace<void>(
      oldRoute: ModalRoute.of(chat)!,
      newRoute: MaterialPageRoute(
        builder: (_) => const Scaffold(body: Text('Elsewhere')),
      ),
    );
    await frames();
    expect(find.byType(ChatScreen), findsNothing);
    expect(_sheetPrivate, findsOneWidget);
  }

  Future<void> type(String value) async {
    await tester.enterText(_input, value);
    await frames();
  }

  Future<void> send() async {
    await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
    await tester.pump();
  }

  /// Sends one voice message; the send then waits for real file work.
  Future<void> sendVoice({required bool recorded, String? caption}) async {
    final name = recorded ? 'take.wav' : 'memo.wav';
    final file = File('${root.path}/source-${_sources++}/$name')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(voiceWav());
    if (caption != null) await type(caption);
    if (recorded) {
      tester
          .widget<HoldToRecordControl<String>>(
            find.byType(HoldToRecordControl<String>),
          )
          .onCompleted(file.path);
      await tester.pump();
      return;
    }
    picker.file = file;
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.chatAddToChatButton)),
    );
    await frames();
    await tester.tap(find.text(l10n.files));
    await settle(() => tray == 1, 'the picked file');
    await frames();
    await send();
  }

  /// Sends a text message, which the runtime saves in its chat.
  Future<void> sendText() async {
    runtime.sendResult = (request) async {
      // A voice message already has its row.
      if (request.existingUserMessageId == null) {
        await MessageRepositoryImpl(db).createMessage(
          conversationId: request.conversationId,
          content: request.text,
          role: MessageRole.user,
        );
      }
      return const RuntimeSendResult(status: RuntimeSendStatus.started);
    };
    await type('$_word text');
    await send();
  }

  /// Runs [sendMessage] until right before its chat is stored, then opens the
  /// + sheet and leaves it open.
  Future<Completer<void>> openSheetDuringInsert(
    Future<void> Function() sendMessage,
  ) async {
    final hold = writes.creation = Completer<void>();
    await sendMessage();
    await settle(() => writes.creations == 1, 'the chat insert');
    writes.creation = null;
    await openSheet();
    return hold;
  }

  Future<void> handoff() async {
    await settle(() => runtime.sends.isNotEmpty, 'the handoff');
    await quiet();
  }

  /// The only chat, its only message, its search and the pending flag.
  Future<void> expectOnlyChat({required bool private}) async {
    final chat = (await chats()).single;
    final message = await db.select(db.messages).getSingle();
    expect(message.conversationId, chat.id);
    expect(settings(chat)['privateChat'] == true, private);
    expect(await found(), private ? 0 : 1);
    expect(privateShown, isFalse);
  }

  /// Starts a voice send and stops it right before its chat is stored.
  Future<Completer<void>> holdInsert({
    required bool recorded,
    String? caption,
  }) async {
    final hold = writes.creation = Completer<void>();
    await sendVoice(recorded: recorded, caption: caption);
    await settle(() => writes.creations == 1, 'the chat insert');
    writes.creation = null;
    return hold;
  }

  /// Fails a send after Private went on and off while its chat was created.
  Future<void> failAfterOnThenOff({
    required bool recorded,
    String? caption,
    String when = _failInsert,
  }) async {
    await failWrites(when);
    final hold = await holdInsert(recorded: recorded, caption: caption);
    await onThenOff();
    hold.complete();
    await expectFailed(caption: caption);
    await allowWrites();
  }

  /// The failure is visible and the draft is still in the composer.
  Future<void> expectFailed({String? caption}) async {
    await settle(
      () => find.text(l10n.failedToSend).evaluate().isNotEmpty,
      'the failure notice',
    );
    await tester.pump(const Duration(seconds: 6));
    await quiet();
    expect(tray, 1);
    expect(text, caption ?? '');
    expect(runtime.sends, isEmpty);
    expect(await db.select(db.messages).get(), isEmpty);
  }

  Future<void> removeVoice() async {
    final preview = tester.widget<AttachmentPreview>(
      find.byType(AttachmentPreview),
    );
    preview.onRemove(preview.attachments.single);
    await frames(2);
    expect(tray, 0);
  }

  Future<void> show(Widget page) async {
    unawaited(
      tester
          .state<NavigatorState>(find.byType(Navigator).first)
          .pushReplacement<void, void>(MaterialPageRoute(builder: (_) => page)),
    );
    await frames(12);
  }

  Future<List<Conversation>> chats() => db.select(db.conversations).get();

  Future<int> found() async {
    final result =
        await DriftSessionSearchService(db, MessageRepositoryImpl(db)).run(
          const SessionSearchArgs(query: _word, limit: 10),
          currentConversationId: 0,
        );
    return (result['results']! as List).length;
  }

  Map<String, Object?> settings(Conversation chat) =>
      switch (chat.agentSettings) {
        final String json => jsonDecode(json) as Map<String, Object?>,
        null => const {},
      };

  /// The message sent last, checked by its chat, its search and its handoff.
  Future<Conversation> expectSent({
    required bool private,
    int handoffs = 1,
  }) async {
    await settle(() => runtime.sends.length >= handoffs, 'handoff $handoffs');
    await quiet();
    expect(runtime.sends, hasLength(handoffs));
    final messages = await db.select(db.messages).get();
    expect(messages, hasLength(handoffs));
    final chat = (await chats()).singleWhere(
      (chat) => chat.id == messages.last.conversationId,
    );
    expect(settings(chat)['privateChat'] == true, private);
    expect(await found(), private ? 0 : 1);
    expect(privateShown, isFalse);
    expect(
      logs.lastWhere(
        (line) =>
            line.contains('event=${LogEvents.settingsSnapshotObserved.id}'),
      ),
      contains('privateChat=$private'),
    );
    return chat;
  }

  Future<void> expectOneFile() async {
    final message = await db.select(db.messages).getSingle();
    final file = await db.select(db.attachments).getSingle();
    expect(file.messageId, message.id);
    expect(await chats(), hasLength(1));
  }
}

void _voiceTest(
  String name,
  Future<void> Function(_Home home) body, {
  bool holdAdmission = false,
}) {
  testWidgets(name, (tester) async {
    tester.view
      ..physicalSize = const Size(500, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await initTestPreferences(
      values: {'last_used_model_key': testModelGpt4o.uniqueKey},
    );
    final root = Directory.systemTemp.createTempSync('voice-private-');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    AppDirectories.clearCache();
    final previousPicker = FilePickerPlatform.instance;
    final picker = _Picker();
    FilePickerPlatform.instance = picker;
    final helpers = createTestOverrides(
      models: const [
        testModelGpt4o,
        UnifiedModel(
          id: 'google/gemini-3-flash-preview',
          name: 'Local transcript',
          provider: ApiProviderType.openRouter,
          supportsAudio: true,
        ),
      ],
    );
    await helpers.db.close();
    final writes = _Writes();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(writes),
    );
    final home = _Home(tester, root, db, picker, writes)
      ..logs = captureServiceFailureLogs();
    if (holdAdmission) home.admission = Completer<bool>();
    try {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...helpers.overrides.where(
              (item) => item.origin != databaseProvider,
            ),
            databaseProvider.overrideWithValue(db),
            ...streamOverrides(),
            asyncOpenRouterServiceProvider.overrideWithValue(
              AsyncData(_transcriber()),
            ),
            zdrEnabledProvider.overrideWithValue(false),
            agentRuntimeFacadeProvider.overrideWithValue(home.runtime),
            freeTierSelectedOpenRouterProvider.overrideWithValue(holdAdmission),
            freeTierOffWithAgentProvider.overrideWith(
              (ref) => home.admission?.future ?? Future.value(false),
            ),
          ],
          child: const ChatScreen(),
        ),
      );
      home.container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
      );
      await home.frames(12);
      await body(home);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 6));
      await home.runtime.dispose();
      await tester.runAsync(db.close);
      AppDirectories.clearCache();
      PathProviderPlatform.instance = paths;
      FilePickerPlatform.instance = previousPicker;
      root.deleteSync(recursive: true);
    }
  });
}

MockOpenRouterService _transcriber() {
  final service = MockOpenRouterService();
  when(() => service.consentAdmission).thenReturn(null);
  when(() => service.isFreeTier).thenReturn(false);
  when(
    () => service.streamMessage(
      transferPurpose: AiTransferPurpose.transcription,
      transferOperation: any(named: 'transferOperation'),
      requestIsCurrent: any(named: 'requestIsCurrent'),
      cancelToken: any(named: 'cancelToken'),
      modelId: any(named: 'modelId'),
      messages: any(named: 'messages'),
      temperature: any(named: 'temperature'),
      maxTokens: any(named: 'maxTokens'),
      reasoningEffort: any(named: 'reasoningEffort'),
      topP: any(named: 'topP'),
      topK: any(named: 'topK'),
      minP: any(named: 'minP'),
      topA: any(named: 'topA'),
      frequencyPenalty: any(named: 'frequencyPenalty'),
      presencePenalty: any(named: 'presencePenalty'),
      repetitionPenalty: any(named: 'repetitionPenalty'),
      seed: any(named: 'seed'),
      stopSequences: any(named: 'stopSequences'),
      supportsImageGeneration: any(named: 'supportsImageGeneration'),
      zdrEnabled: any(named: 'zdrEnabled'),
      webSearchEnabled: any(named: 'webSearchEnabled'),
      webSearchSettings: any(named: 'webSearchSettings'),
      tools: any(named: 'tools'),
    ),
  ).thenAnswer(
    (_) => Stream.value(
      const StreamingChunk(content: '$_word spoken', finishReason: 'stop'),
    ),
  );
  return service;
}

void main() {
  for (final recorded in [true, false]) {
    final kind = recorded ? 'recording' : 'WAV file';

    group('keeps Private for a $kind', () {
      _voiceTest('turned on then off before a failed send that is retried', (
        home,
      ) async {
        await home.failAfterOnThenOff(recorded: recorded, caption: _caption);
        await home.send();
        await home.expectSent(private: true);
      });

      _voiceTest('turned on then off while the chat is created', (home) async {
        final hold = await home.holdInsert(recorded: recorded);
        await home.onThenOff();
        hold.complete();
        await home.expectSent(private: true);
        await home.expectOneFile();
      });

      _voiceTest('on at Send and off while the chat is created', (home) async {
        await home.setPrivate(true);
        final hold = await home.holdInsert(recorded: recorded);
        await home.setPrivate(false);
        hold.complete();
        await home.expectSent(private: true);
        await home.expectOneFile();
      });

      _voiceTest('turned on while the picked autonomy is stored', (home) async {
        home.autonomy = AgentAutonomyMode.semiAutonomous;
        final hold = home.writes.settings = Completer<void>();
        await home.sendVoice(recorded: recorded);
        await home.settle(
          () => home.writes.settingsWrites == 1,
          'the settings write',
        );
        await home.setPrivate(true);
        hold.complete();
        final chat = await home.expectSent(private: true);
        expect(
          home.settings(chat)['autonomy'],
          AgentAutonomyMode.semiAutonomous.jsonName,
        );
      });

      _voiceTest('whose late Private choice could not be stored', (home) async {
        home.autonomy = AgentAutonomyMode.semiAutonomous;
        await home.failWrites(
          '$_failSettings '
          "WHEN json_extract(NEW.agent_settings, '\$.privateChat') = 1",
        );
        final hold = home.writes.settings = Completer<void>();
        await home.sendVoice(recorded: recorded);
        await home.settle(
          () => home.writes.settingsWrites == 1,
          'the settings write',
        );
        await home.onThenOff();
        hold.complete();
        await home.expectFailed();
        await home.allowWrites();
        await home.send();
        await home.expectSent(private: true);
      });

      for (final caption in [null, _caption]) {
        _voiceTest('on at Send and off during free-tier admission, '
            'caption=${caption != null}', (home) async {
          await home.setPrivate(true);
          await home.sendVoice(recorded: recorded, caption: caption);
          await home.setPrivate(false);
          expect(home.writes.creations, 0);
          home.admission!.complete(false);
          await home.expectSent(private: true);
        }, holdAdmission: true);
      }

      _voiceTest('retried after its settings write failed', (home) async {
        home.autonomy = AgentAutonomyMode.semiAutonomous;
        await home.failAfterOnThenOff(recorded: recorded, when: _failSettings);
        await home.send();
        await home.expectSent(private: true);
      });
    });

    group('existing behaviour of a $kind', () {
      _voiceTest('is ordinary when Private is never touched', (home) async {
        await home.sendVoice(recorded: recorded);
        await home.expectSent(private: false);
      });

      _voiceTest('stays private when Private is left on for a retry', (
        home,
      ) async {
        await home.setPrivate(true);
        await home.failWrites(_failInsert);
        await home.sendVoice(recorded: recorded, caption: _caption);
        await home.expectFailed(caption: _caption);
        await home.allowWrites();
        await home.send();
        await home.expectSent(private: true);
      });

      _voiceTest('leaves a new voice message ordinary after removal', (
        home,
      ) async {
        await home.failAfterOnThenOff(recorded: recorded);
        await home.removeVoice();
        await home.sendVoice(recorded: recorded);
        await home.expectSent(private: false);
      });

      _voiceTest('leaves a text message ordinary after removal', (home) async {
        await home.failAfterOnThenOff(recorded: recorded);
        await home.removeVoice();
        await home.type('$_word text');
        await home.send();
        // The runtime saves a text message; the fake one only receives it.
        await home.settle(() => home.runtime.sends.isNotEmpty, 'the handoff');
        await home.quiet();
        expect(home.runtime.sends, hasLength(1));
        final chat = (await home.chats()).single;
        expect(home.settings(chat)['privateChat'], isNull);
      });

      _voiceTest('leaves the next new chat ordinary', (home) async {
        await home.setPrivate(true);
        await home.sendVoice(recorded: recorded);
        await home.expectSent(private: true);
        await home.show(const ChatScreen(key: ValueKey('next')));
        await home.sendVoice(recorded: recorded);
        await home.expectSent(private: false, handoffs: 2);
      });

      _voiceTest('creates only private chats after the screen closes', (
        home,
      ) async {
        final hold = await home.holdInsert(recorded: recorded);
        await home.setPrivate(true);
        await home.show(const Scaffold(body: Text('Elsewhere')));
        hold.complete();
        await home.settle(() => !home.privateShown, 'the stored choice');
        await home.quiet();
        final chats = await home.chats();
        expect(chats, isNotEmpty);
        for (final chat in chats) {
          expect(home.settings(chat)['privateChat'], isTrue);
        }
      });

      _voiceTest('shows a failed settings write', (home) async {
        home.autonomy = AgentAutonomyMode.semiAutonomous;
        await home.failWrites(_failSettings);
        await home.sendVoice(recorded: recorded);
        await home.expectFailed();
      });
    });
  }

  _voiceTest('a caption added after a failed recording keeps Private', (
    home,
  ) async {
    await home.failAfterOnThenOff(recorded: true);
    await home.type(_caption);
    await home.send();
    await home.expectSent(private: true);
  });

  final messages = <String, Future<void> Function(_Home home)>{
    'recording': (home) => home.sendVoice(recorded: true),
    'WAV file': (home) => home.sendVoice(recorded: false),
    'text message': (home) => home.sendText(),
  };
  for (final MapEntry(key: kind, value: sendMessage) in messages.entries) {
    group('a + sheet open since before the chat of a $kind existed', () {
      _voiceTest('makes the created chat private', (home) async {
        final hold = await home.openSheetDuringInsert(() => sendMessage(home));
        hold.complete();
        await home.handoff();
        await home.setPrivateInOpenSheet(true);
        await home.expectOnlyChat(private: true);
      });

      _voiceTest('makes it private before the message is accepted', (
        home,
      ) async {
        final hold = await home.openSheetDuringInsert(() => sendMessage(home));
        final prompt = home.writes.defaultPrompt = Completer<void>();
        hold.complete();
        await home.settle(
          () => home.writes.heldPromptReads > 0,
          'the default prompt read',
        );
        await home.quiet();
        await home.setPrivateInOpenSheet(true);
        expect(home.runtime.sends, isEmpty);
        home.writes.defaultPrompt = null;
        prompt.complete();
        await home.handoff();
        await home.expectOnlyChat(private: true);
      });

      _voiceTest('still shows Private that was on at Send', (home) async {
        await home.setPrivate(true);
        final hold = await home.openSheetDuringInsert(() => sendMessage(home));
        expect(home.sheetShowsPrivate, isTrue);
        hold.complete();
        await home.handoff();
        expect(home.sheetShowsPrivate, isTrue);
        await home.expectOnlyChat(private: true);
      });

      for (final private in [true, false]) {
        _voiceTest('locks the switch until the chat is read, '
            'private=$private', (home) async {
          final read = await home.holdCreatedChatRead(
            () => sendMessage(home),
            private: private,
          );
          final settingsWrites = home.writes.settingsWrites;
          home.expectSheetPrivate(on: private, works: false);
          await home.tester.tap(home._sheetPrivate);
          await home.tester.tap(home._sheetSwitch);
          await home.quiet();
          home.expectSheetPrivate(on: private, works: false);
          expect(home.writes.settingsWrites, settingsWrites);
          expect(home.privateShown, isFalse);
          await home.finishCreatedChatRead(read);
          home.expectSheetPrivate(on: private, works: true);
          await home.expectOnlyChat(private: private);
          await home.setPrivateInOpenSheet(!private);
          await home.expectOnlyChat(private: !private);
        });

        _voiceTest('ignores a press that began before the chat was read, '
            'private=$private', (home) async {
          final read = await home.holdCreatedChatRead(
            () => sendMessage(home),
            private: private,
          );
          final press = await home.tester.startGesture(
            home.tester.getCenter(home._sheetPrivate),
          );
          await home.frames();
          await home.finishCreatedChatRead(read);
          await press.up();
          await home.quiet();
          home.expectSheetPrivate(on: private, works: true);
          await home.expectOnlyChat(private: private);
        });

        _voiceTest('ignores a drag that began before the chat was read, '
            'private=$private', (home) async {
          final read = await home.holdCreatedChatRead(
            () => sendMessage(home),
            private: private,
          );
          final drag = await home.tester.startGesture(
            home.tester.getCenter(home._sheetSwitch),
          );
          final away = Offset(private ? -30 : 30, 0);
          await drag.moveBy(away);
          await home.frames();
          await home.finishCreatedChatRead(read);
          await drag.moveBy(away);
          await drag.up();
          await home.quiet();
          home.expectSheetPrivate(on: private, works: true);
          await home.expectOnlyChat(private: private);
        });
      }

      _voiceTest('leaves the next new chat ordinary', (home) async {
        final hold = await home.openSheetDuringInsert(() => sendMessage(home));
        hold.complete();
        await home.handoff();
        await home.setPrivateInOpenSheet(true);
        await home.closeSheet();
        await home.show(const ChatScreen(key: ValueKey('next')));
        await home.sendVoice(recorded: true);
        await home.expectSent(private: false, handoffs: 2);
      });

      for (final bound in [false, true]) {
        _voiceTest('survives a replaced screen, chat bound=$bound', (
          home,
        ) async {
          final hold = await home.openSheetDuringInsert(
            () => sendMessage(home),
          );
          if (bound) {
            hold.complete();
            await home.handoff();
          }
          await home.replaceScreenBelowSheet();
          if (!bound) hold.complete();
          await home.quiet();
          await home.setPrivateInOpenSheet(true);
          await home.closeSheet();
        });
      }
    });
  }

  _voiceTest('a failed read of the created chat unlocks the switch', (
    home,
  ) async {
    final read = await home.holdCreatedChatRead(home.sendText, private: true);
    home.expectSheetPrivate(on: true, works: false);
    read.completeError(StateError('synthetic read failure'));
    await home.settle(() => home.sheetPrivateWorks, 'the unlocked switch');
    home.expectSheetPrivate(on: false, works: true);
  });

  for (final onSwitch in [true, false]) {
    final target = onSwitch ? 'switch' : 'row';
    Finder touched(_Home home) =>
        onSwitch ? home._sheetSwitch : home._sheetPrivate;

    _voiceTest('a press on the $target right before the sheet gets the private '
        'chat keeps Private', (home) async {
      await home.setPrivate(true);
      final insert = await home.openSheetDuringInsert(home.sendText);
      insert.complete();
      await home.settle(() => !home.sheetShowsPrivate, 'the frame before');
      final press = await home.tester.startGesture(
        home.tester.getCenter(touched(home)),
      );
      // The read ends before the next frame, so the row is never locked.
      final chat = conversationProvider((await home.chats()).single.id);
      await home.tester.runAsync(() => home.container.read(chat.future));
      await home.tester.pump();
      home.expectSheetPrivate(on: true, works: true);
      await press.up();
      await home.handoff();
      await home.expectOnlyChat(private: true);
    });

    _voiceTest('a press on the $target after a failed read keeps Private when '
        'the next read succeeds', (home) async {
      await home.failThenHoldTouch(touched(home));
      expect(home.settings((await home.chats()).single)['privateChat'], isTrue);
    });

    for (final private in [true, false]) {
      for (final moved in [true, false]) {
        _voiceTest('a touch on the $target may finish after the chat exists, '
            'private=$private, moved=$moved', (home) async {
          late final TestGesture press;
          final read = await home.holdCreatedChatRead(
            home.sendText,
            private: private,
            beforeChatExists: () async => press = await home.tester
                .startGesture(home.tester.getCenter(touched(home))),
          );
          home.expectSheetPrivate(on: private, works: true);
          if (moved) await press.moveBy(const Offset(0, -80));
          await press.up();
          await home.frames();
          expect(home.sheetPrivateWorks, isFalse);
          await home.finishCreatedChatRead(read);
          final result = moved ? private : !private;
          home.expectSheetPrivate(on: result, works: true);
          await home.expectOnlyChat(private: result);
        });
      }
    }

    _voiceTest('a touch moved off the $target is not remembered', (home) async {
      await home.failThenHoldTouch(touched(home), moved: -80);
      // A screen reader has no touch: it reverses the current value.
      final label = RegExp(home.l10n.runtimeComposerPrivateChat);
      home.tester.semantics.tap(find.semantics.byLabel(label));
      await home.settle(() => !home.sheetShowsPrivate, 'the switch');
      await home.quiet();
      expect(home.settings((await home.chats()).single)['privateChat'], isNull);
    });
  }

  for (final recorded in [true, false]) {
    _voiceTest('on then off in an open sheet before the chat exists keeps '
        'Private, recorded=$recorded', (home) async {
      final hold = await home.openSheetDuringInsert(
        () => home.sendVoice(recorded: recorded),
      );
      await home.setPrivateInOpenSheet(true);
      await home.setPrivateInOpenSheet(false);
      hold.complete();
      await home.handoff();
      await home.expectOnlyChat(private: true);
    });
  }

  _voiceTest('a held pointer decides only one of two keyboard toggles', (
    home,
  ) async {
    await home.sendVoice(recorded: true);
    final chat = await home.expectSent(private: false);
    await home.show(ChatScreen(conversationId: chat.id));
    await home.openSheet();
    final row = home.tester.getCenter(home._sheetPrivate);
    final press = await home.tester.startGesture(row);
    for (final private in [true, false]) {
      await home.pressEnterOnRow();
      home.expectSheetPrivate(on: private, works: true);
      await home.expectOnlyChat(private: private);
    }
    await press.cancel();
  });

  for (final button in [kSecondaryButton, kPrimaryButton]) {
    _voiceTest('button $button held in a slow write is ignored', (home) async {
      await home.sendVoice(recorded: true);
      final chat = await home.expectSent(private: false);
      await home.show(ChatScreen(conversationId: chat.id));
      await home.openSheet();
      await home.setPrivateInOpenSheet(true);
      final write = home.writes.settings = Completer<void>();
      await home.tester.tap(home._sheetPrivate);
      await home.frames();
      expect(home.sheetPrivateWorks, isFalse);
      final press = await home.tester.startGesture(
        home.tester.getCenter(home._sheetPrivate),
        kind: PointerDeviceKind.mouse,
        buttons: button,
      );
      write.complete();
      await home.quiet();
      home.expectSheetPrivate(on: false, works: true);
      await home.pressEnterOnRow();
      await home.expectOnlyChat(private: true);
      await press.cancel();
    });
  }

  for (final private in [true, false]) {
    _voiceTest('a sheet closed during a slow write still updates the chat, '
        'private=$private', (home) async {
      if (!private) await home.setPrivate(true);
      await home.sendVoice(recorded: true);
      final chat = await home.expectSent(private: !private);
      await home.show(ChatScreen(conversationId: chat.id));
      final indicator = find.byKey(
        const ValueKey('runtime-composer-private-indicator'),
      );
      expect(indicator, private ? findsNothing : findsOneWidget);
      await home.openSheet();
      final write = home.writes.settings = Completer<void>();
      await home.tester.tap(home._sheetPrivate);
      await home.frames();
      expect(home.sheetPrivateWorks, isFalse);
      await home.closeSheet();
      write.complete();
      await home.quiet();
      expect(indicator, private ? findsOneWidget : findsNothing);
      await home.expectOnlyChat(private: private);
    });
  }

  _voiceTest('the sheet of an existing chat changes that chat', (home) async {
    await home.sendVoice(recorded: true);
    final chat = await home.expectSent(private: false);
    await home.show(ChatScreen(conversationId: chat.id));
    await home.openSheet();
    await home.setPrivateInOpenSheet(true);
    await home.expectOnlyChat(private: true);
    await home.setPrivateInOpenSheet(false);
    await home.expectOnlyChat(private: false);
  });
}
