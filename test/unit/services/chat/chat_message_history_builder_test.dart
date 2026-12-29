// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart'
    show chatHistoryAttachmentCacheProvider, chatMessageHistoryBuilderProvider;
import 'package:archive/archive.dart';
import 'package:unboundchat/services/chat/chat_history_attachment_cache.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' as tables;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/chat/chat_message_history_builder.dart';

import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_provider_overrides.dart';

import '../../../helpers/test_models.dart';

void main() {
  setUpAll(() {
    registerFallbackValue(const ToolCall(id: '', name: '', arguments: {}));
  });

  late Directory tempDir;
  late LocalDataIdentity identity;
  late Map<int, List<Attachment>> attachments;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('chat_history_builder_');
    identity = const LocalDataIdentity.guest();
    attachments = {};
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  ChatMessageHistoryBuilder builder() => ChatMessageHistoryBuilder(
    loadAttachments: (messageId) async => attachments[messageId] ?? const [],
    currentIdentity: () => identity,
    isPartitionReady: () => true,
  );

  test('retry reuses the initial send cache payload', () async {
    SharedPreferences.setMockInitialValues({});
    final setup = createTestOverrides();
    final api = MockOpenRouterService();
    when(() => api.isFreeTier).thenReturn(false);
    when(() => api.getBalance()).thenAnswer(
      (_) async => const OpenRouterBalance(
        usage: 0,
        usageDaily: 0,
        usageWeekly: 0,
        usageMonthly: 0,
        isFreeTier: false,
      ),
    );
    final requests = <List<ChatMessage>>[];
    when(
      () => api.streamMessage(
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: any(named: 'transferOperation'),
        requestIsCurrent: any(named: 'requestIsCurrent'),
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
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer((invocation) {
      requests.add(
        List<ChatMessage>.of(
          invocation.namedArguments[#messages] as List<ChatMessage>,
        ),
      );
      return Stream.value(
        const StreamingChunk(content: 'Done.', finishReason: 'stop'),
      );
    });
    final container = ProviderContainer(
      overrides: [
        ...setup.overrides.where(
          (override) => override.origin != chatStreamingServiceProvider,
        ),
        asyncOpenRouterServiceProvider.overrideWith((_) async => api),
        zdrEnabledProvider.overrideWith((_) => false),
      ],
    );
    addTearDown(() async {
      await container
          .read(chatStreamingServiceProvider)
          .cancelAllSessionsAndWait();
      // Completion publishes status before its last DB writes settle.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      container.dispose();
      await setup.db.close();
    });
    final conversation = await insertTestConversation(
      setup.db,
      title: 'Cache wiring',
    );
    final user = await insertTestMessage(
      setup.db,
      conversationId: conversation.id,
      content: 'Read this image.',
    );
    final file = File('${tempDir.path}/wiring.png');
    await file.writeAsBytes(List<int>.generate(256, (index) => index));
    await container
        .read(attachmentRepositoryProvider)
        .createAttachment(
          messageId: user.id,
          filePath: file.path,
          fileName: 'wiring.png',
          type: tables.AttachmentType.image,
          fileSize: await file.length(),
          mimeType: 'image/png',
        );
    final initialBuilder = container.read(chatMessageHistoryBuilderProvider);
    final initial = await initialBuilder.build(
      messages: [user],
      model: testModelGpt4o,
      expectedIdentity: identity,
    );
    final cache = container.read(chatHistoryAttachmentCacheProvider);
    expect(initialBuilder.cache, same(cache));
    expect(cache.entryCount, 1);
    final encoded = initial.single.images.single.base64Data;
    final assistant = await insertTestMessage(
      setup.db,
      conversationId: conversation.id,
      content: '',
      role: tables.MessageRole.assistant,
      status: tables.MessageStatus.failed,
    );
    final service = container.read(chatStreamingServiceProvider);
    final session = await service.retryMessage(
      conversationId: conversation.id,
      failedMessageId: assistant.id,
      model: testModelGpt4o,
    );
    expect(session, isNotNull);
    if (!session!.isComplete && !session.isCancelled) {
      await session.statusStream
          .firstWhere((status) => status != StreamingStatus.streaming)
          .timeout(const Duration(seconds: 10));
    }
    expect(session.error, isNull);
    expect(requests, hasLength(1));
    final rebuilt = requests.last.firstWhere(
      (message) => message.role == 'user',
    );
    expect(rebuilt.images.single.base64Data, encoded);
    // Equal bytes are insufficient: a second encoding allocates a new
    // string. Object identity proves the real path served the cached one.
    expect(identical(rebuilt.images.single.base64Data, encoded), isTrue);
    expect(cache.entryCount, 1);
  });

  for (final extension in ['png', 'pdf', 'txt', 'docx']) {
    test('cached $extension is read once and preserves the payload', () async {
      final file = File('${tempDir.path}/cached.$extension');
      if (extension == 'docx') {
        final xml = utf8.encode(
          '<w:document xmlns:w="urn:test"><w:body>'
          '<w:p><w:r><w:t>Cached text</w:t></w:r></w:p>'
          '</w:body></w:document>',
        );
        await file.writeAsBytes(
          ZipEncoder().encode(
            Archive()
              ..addFile(ArchiveFile('word/document.xml', xml.length, xml)),
          ),
        );
      } else {
        await file.writeAsString('Cached text');
      }
      attachments[1] = [
        _attachment(
          messageId: 1,
          file: file,
          name: 'cached.$extension',
          type: extension == 'png'
              ? tables.AttachmentType.image
              : tables.AttachmentType.document,
          mimeType: extension == 'png'
              ? 'image/png'
              : extension == 'pdf'
              ? 'application/pdf'
              : 'text/plain',
        ),
      ];
      var reads = 0;
      final cache = ChatHistoryAttachmentCache();
      ChatMessageHistoryBuilder cachedBuilder() => ChatMessageHistoryBuilder(
        loadAttachments: (id) async => attachments[id] ?? [],
        currentIdentity: () => identity,
        isPartitionReady: () => true,
        cache: cache,
        readFileChunks: (file, maxBytes) {
          reads++;
          return file.openRead(0, maxBytes + 1);
        },
      );
      final first = await cachedBuilder().build(
        messages: [_message(1, tables.MessageRole.user, 'Read')],
        model: testModelGpt4o,
        expectedIdentity: identity,
      );
      final second = await cachedBuilder().build(
        messages: [_message(1, tables.MessageRole.user, 'Read')],
        model: testModelGpt4o,
        expectedIdentity: identity,
      );
      expect(reads, 1);
      expect(second.single.content, first.single.content);
      expect(
        second.single.images.map((e) => e.base64Data),
        first.single.images.map((e) => e.base64Data),
      );
      expect(
        second.single.files.map((e) => e.base64Data),
        first.single.files.map((e) => e.base64Data),
      );
      if (extension == 'txt' || extension == 'docx') {
        expect(second.single.content, contains('Cached text'));
        expect(first.single.sourceData, contains(AiTransferData.document));
        expect(second.single.sourceData, first.single.sourceData);
      }
    });
  }

  test(
    'changed length rereads; old account still rejected after priming',
    () async {
      final file = File('${tempDir.path}/changed.txt');
      await file.writeAsString('old');
      attachments[1] = [
        _attachment(messageId: 1, file: file, name: 'changed.txt'),
      ];
      var reads = 0;
      final expectedIdentity = identity;
      final cachedBuilder = ChatMessageHistoryBuilder(
        loadAttachments: (id) async => attachments[id] ?? [],
        currentIdentity: () => identity,
        isPartitionReady: () => true,
        cache: ChatHistoryAttachmentCache(),
        readFileChunks: (file, maxBytes) {
          reads++;
          return file.openRead(0, maxBytes + 1);
        },
      );
      Future<dynamic> build() => cachedBuilder.build(
        messages: [_message(1, tables.MessageRole.user, 'Read')],
        model: testModelGpt4o,
        expectedIdentity: expectedIdentity,
      );
      await build();
      await file.writeAsString('new content');
      final result = await build();
      expect(reads, 2);
      expect(result.single.content, contains('new content'));
      identity = LocalDataIdentity.authenticated('other');
      await expectLater(
        build(),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(reads, 2);
    },
  );

  test('cache hits still enforce request limits and missing files', () async {
    final file = File('${tempDir.path}/limits.txt');
    await file.writeAsString('safe');
    attachments[1] = [
      _attachment(messageId: 1, file: file, name: 'limits.txt'),
    ];
    final cache = ChatHistoryAttachmentCache();
    var reads = 0;
    ChatMessageHistoryBuilder limited(int maxBytes) =>
        ChatMessageHistoryBuilder(
          loadAttachments: (id) async => attachments[id] ?? [],
          currentIdentity: () => identity,
          isPartitionReady: () => true,
          cache: cache,
          maxAttachmentBytes: maxBytes,
          readFileChunks: (file, maxBytes) async* {
            reads++;
            // Model a file growing between the stat and the bounded read.
            yield 'sixsix'.codeUnits;
          },
        );
    await limited(10).build(
      messages: [_message(1, tables.MessageRole.user, 'Read')],
      model: testModelGpt4o,
      expectedIdentity: identity,
    );
    await expectLater(
      limited(5).build(
        messages: [_message(1, tables.MessageRole.user, 'Read')],
        model: testModelGpt4o,
        expectedIdentity: identity,
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>().having(
          (error) => error.reason,
          'reason',
          ChatHistoryAttachmentFailure.tooLarge,
        ),
      ),
    );
    await file.delete();
    await expectLater(
      limited(10).build(
        messages: [_message(1, tables.MessageRole.user, 'Read')],
        model: testModelGpt4o,
        expectedIdentity: identity,
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>().having(
          (error) => error.reason,
          'reason',
          ChatHistoryAttachmentFailure.missing,
        ),
      ),
    );
    expect(reads, 1);
  });

  test('provider clears on account, partition access, and disposal', () {
    final container = ProviderContainer();
    final cache = container.read(chatHistoryAttachmentCacheProvider);
    final key = (
      identity: identity,
      attachmentId: 1,
      filePath: '/attachment',
      fileLength: 3,
      mtimeMillis: 1,
    );
    void prime() => cache.store(
      key,
      const ChatHistoryTextAttachment(text: 'abc', byteLength: 3),
    );
    prime();
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('other'));
    expect(cache.entryCount, 0);
    prime();
    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
    expect(cache.entryCount, 0);
    prime();
    container.dispose();
    expect(cache.entryCount, 0);
    expect(cache.storedBytes, 0);
  });

  test('build drops an oversized old turn by model token budget', () async {
    final history = await builder().build(
      messages: [
        _message(1, tables.MessageRole.user, 'x' * 200000),
        _message(2, tables.MessageRole.assistant, 'Old reply'),
        _message(3, tables.MessageRole.user, 'Latest'),
      ],
      model: const UnifiedModel(
        id: 'small',
        name: 'Small',
        provider: ApiProviderType.openRouter,
        contextLength: 8000,
      ),
      expectedIdentity: identity,
    );
    expect(history.map((message) => message.content), ['Latest']);
  });

  test(
    'build refuses an oversized final document with a typed reason',
    () async {
      final document = File('${tempDir.path}/huge.pdf');
      await document.writeAsBytes(List.filled(32000, 1));
      attachments[1] = [
        _attachment(
          messageId: 1,
          file: document,
          name: 'huge.pdf',
          mimeType: 'application/pdf',
        ),
      ];
      await expectLater(
        builder().build(
          messages: [_message(1, tables.MessageRole.user, 'Read this')],
          model: const UnifiedModel(
            id: 'small',
            name: 'Small',
            provider: ApiProviderType.openRouter,
            contextLength: 8000,
          ),
          expectedIdentity: identity,
        ),
        throwsA(
          isA<ChatHistoryAttachmentException>()
              .having(
                (error) => error.reason,
                'reason',
                ChatHistoryAttachmentFailure.contextTooLarge,
              )
              .having((error) => error.fileNames, 'fileNames', ['huge.pdf']),
        ),
      );
    },
  );

  test('build counts continuation prompt and tool schemas', () async {
    await expectLater(
      builder().build(
        messages: [_message(1, tables.MessageRole.user, 'Next')],
        model: const UnifiedModel(
          id: 'small',
          name: 'Small',
          provider: ApiProviderType.openRouter,
          contextLength: 8000,
        ),
        expectedIdentity: identity,
        systemPrompt: ChatMessage(role: 'system', content: 's' * 12000),
        tools: [
          {'description': 't' * 12000},
        ],
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>().having(
          (error) => error.reason,
          'reason',
          ChatHistoryAttachmentFailure.contextTooLarge,
        ),
      ),
    );
  });

  test('normal context keeps roles and rehydrated document text', () async {
    final document = File('${tempDir.path}/normal.txt');
    await document.writeAsString('Keep this document.');
    attachments[1] = [
      _attachment(messageId: 1, file: document, name: 'normal.txt'),
    ];
    final history = await builder().build(
      messages: [
        _message(1, tables.MessageRole.user, 'Read'),
        _message(2, tables.MessageRole.assistant, 'Done'),
        _message(3, tables.MessageRole.user, 'Explain'),
      ],
      model: testModelGpt4o,
      expectedIdentity: identity,
    );
    expect(history.map((message) => message.role), [
      'user',
      'assistant',
      'user',
    ]);
    expect(history.first.content, contains('Keep this document.'));
    expect(history[1].content, 'Done');
    expect(history.last.content, 'Explain');
  });

  test('rehydrates a document in a two-turn history while offline', () async {
    final document = File('${tempDir.path}/facts.txt');
    await document.writeAsString('The second page says Zagreb.');
    attachments[1] = [
      _attachment(messageId: 1, file: document, name: 'facts.txt'),
    ];

    final history = await builder().build(
      messages: [
        _message(1, tables.MessageRole.user, 'Read this.'),
        _message(2, tables.MessageRole.assistant, 'I read it.'),
        _message(3, tables.MessageRole.user, 'Explain the second page.'),
      ],
      model: testModelGpt4o,
      expectedIdentity: identity,
    );

    expect(history.map((message) => message.role), [
      'user',
      'assistant',
      'user',
    ]);
    expect(history.first.content, contains('The second page says Zagreb.'));
    expect(history.last.content, 'Explain the second page.');
  });

  test('a caption sent with an untranscribed recording stays out', () async {
    final recording = File('${tempDir.path}/voice.wav');
    await recording.writeAsBytes(const [1, 2, 3]);
    attachments[1] = [
      _attachment(
        messageId: 1,
        file: recording,
        name: 'voice.wav',
        type: tables.AttachmentType.audio,
        mimeType: 'audio/wav',
      ),
    ];
    final history = await builder().build(
      messages: [
        _message(
          1,
          tables.MessageRole.user,
          'Caption of the failed voice message',
          status: tables.MessageStatus.failed,
          requestMetadata: jsonEncode({
            'modelId': 'kept',
            'voiceSend': 'transcription_failed',
          }),
        ),
        _message(2, tables.MessageRole.user, 'Typed instead'),
        _message(
          3,
          tables.MessageRole.user,
          'A sent caption',
          requestMetadata: jsonEncode({'modelId': 'kept'}),
        ),
      ],
      model: testModelGpt4o,
      expectedIdentity: identity,
    );

    expect(history.map((message) => message.content), [
      'Typed instead',
      'A sent caption',
    ]);
    expect(recording.existsSync(), isTrue);
  });

  test('preserves assistant tool-call and tool-result order', () async {
    final history = await builder().build(
      messages: [
        _message(1, tables.MessageRole.user, 'Look it up.'),
        _message(
          2,
          tables.MessageRole.assistant,
          '',
          toolCalls: jsonEncode([
            {
              'id': 'call-1',
              'type': 'function',
              'function': {'name': 'lookup', 'arguments': '{}'},
            },
          ]),
        ),
        _message(3, tables.MessageRole.tool, 'result', toolCallId: 'call-1'),
      ],
      model: testModelGpt4o,
      expectedIdentity: identity,
    );

    expect(history.map((message) => message.role), [
      'user',
      'assistant',
      'tool',
    ]);
    expect(history[1].toolCalls, isNotEmpty);
    expect(history[2].toolCallId, 'call-1');
  });

  test(
    'edit and regenerate can replace text without losing attachments',
    () async {
      final document = File('${tempDir.path}/edit.txt');
      await document.writeAsString('Durable attachment text.');
      attachments[1] = [
        _attachment(messageId: 1, file: document, name: 'edit.txt'),
      ];

      final history = await builder().build(
        messages: [_message(1, tables.MessageRole.user, 'Old question')],
        model: testModelGpt4o,
        expectedIdentity: identity,
        contentOverrides: const {1: 'Edited question'},
      );

      expect(history.single.content, startsWith('Edited question'));
      expect(history.single.content, contains('Durable attachment text.'));
    },
  );

  test('a missing historical file is a visible typed failure', () async {
    final missing = File('${tempDir.path}/missing.txt');
    attachments[1] = [
      _attachment(messageId: 1, file: missing, name: 'missing.txt'),
    ];

    await expectLater(
      builder().build(
        messages: [_message(1, tables.MessageRole.user, 'Read this.')],
        model: testModelGpt4o,
        expectedIdentity: identity,
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>()
            .having(
              (error) => error.reason,
              'reason',
              ChatHistoryAttachmentFailure.missing,
            )
            .having((error) => error.attachmentIds, 'row IDs', [1]),
      ),
    );

    final withoutFile = await builder().build(
      messages: [_message(1, tables.MessageRole.user, 'Read this.')],
      model: testModelGpt4o,
      expectedIdentity: identity,
      excludedAttachmentIds: const {1},
    );
    expect(withoutFile.single.content, 'Read this.');
    expect(withoutFile.single.files, isEmpty);
    expect(withoutFile.single.images, isEmpty);
  });

  test('several missing files can be excluded one choice at a time', () async {
    attachments[1] = [
      _attachment(
        messageId: 1,
        file: File('${tempDir.path}/first.txt'),
        name: 'first.txt',
      ),
      _attachment(
        id: 2,
        messageId: 1,
        file: File('${tempDir.path}/second.txt'),
        name: 'second.txt',
      ),
    ];
    await expectLater(
      builder().build(
        messages: [_message(1, tables.MessageRole.user, 'Read this.')],
        model: testModelGpt4o,
        expectedIdentity: identity,
        excludedAttachmentIds: const {1},
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>().having(
          (error) => error.attachmentIds,
          'second missing row',
          [2],
        ),
      ),
    );
    final withoutEither = await builder().build(
      messages: [_message(1, tables.MessageRole.user, 'Read this.')],
      model: testModelGpt4o,
      expectedIdentity: identity,
      excludedAttachmentIds: const {1, 2},
    );
    expect(withoutEither.single.content, 'Read this.');
  });

  test('stops an image read at the real byte limit', () async {
    final image = File('${tempDir.path}/growing.png');
    await image.writeAsBytes(const [1, 2, 3, 4]);
    attachments[1] = [
      _attachment(
        messageId: 1,
        file: image,
        name: 'growing.png',
        type: tables.AttachmentType.image,
        mimeType: 'image/png',
      ),
    ];
    var readPastLimit = false;
    final cappedBuilder = ChatMessageHistoryBuilder(
      loadAttachments: (messageId) async => attachments[messageId] ?? const [],
      currentIdentity: () => identity,
      isPartitionReady: () => true,
      maxAttachmentBytes: 8,
      readFileChunks: (file, maxBytes) async* {
        expect(maxBytes, 8);
        yield const [1, 2, 3, 4];
        yield const [5, 6, 7, 8, 9];
        readPastLimit = true;
        yield const [10];
      },
    );

    await expectLater(
      cappedBuilder.build(
        messages: [_message(1, tables.MessageRole.user, 'Look at this.')],
        model: testModelGpt4o,
        expectedIdentity: identity,
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>().having(
          (error) => error.reason,
          'reason',
          ChatHistoryAttachmentFailure.tooLarge,
        ),
      ),
    );
    expect(readPastLimit, isFalse);
  });

  test('stops an inline text read at the real byte limit', () async {
    final document = File('${tempDir.path}/growing.txt');
    await document.writeAsString('safe');
    attachments[1] = [
      _attachment(messageId: 1, file: document, name: 'growing.txt'),
    ];
    var readPastLimit = false;
    final cappedBuilder = ChatMessageHistoryBuilder(
      loadAttachments: (messageId) async => attachments[messageId] ?? const [],
      currentIdentity: () => identity,
      isPartitionReady: () => true,
      maxAttachmentBytes: 8,
      readFileChunks: (file, maxBytes) async* {
        expect(maxBytes, 8);
        yield 'safe'.codeUnits;
        yield 'growth'.codeUnits;
        readPastLimit = true;
        yield 'more'.codeUnits;
      },
    );

    await expectLater(
      cappedBuilder.build(
        messages: [_message(1, tables.MessageRole.user, 'Read this.')],
        model: testModelGpt4o,
        expectedIdentity: identity,
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>().having(
          (error) => error.reason,
          'reason',
          ChatHistoryAttachmentFailure.tooLarge,
        ),
      ),
    );
    expect(readPastLimit, isFalse);
  });

  test('uses actual text bytes for the total history limit', () async {
    final first = File('${tempDir.path}/first.txt');
    final second = File('${tempDir.path}/second.txt');
    await first.writeAsString('four');
    await second.writeAsString('four');
    attachments[1] = [
      _attachment(messageId: 1, file: first, name: 'first.txt'),
      _attachment(messageId: 1, file: second, name: 'second.txt'),
    ];
    final cappedBuilder = ChatMessageHistoryBuilder(
      loadAttachments: (messageId) async => attachments[messageId] ?? const [],
      currentIdentity: () => identity,
      isPartitionReady: () => true,
      maxAttachmentBytes: 10,
      readFileChunks: (file, maxBytes) async* {
        yield file.path == first.path ? '123456'.codeUnits : '12345'.codeUnits;
      },
    );

    await expectLater(
      cappedBuilder.build(
        messages: [_message(1, tables.MessageRole.user, 'Read these.')],
        model: testModelGpt4o,
        expectedIdentity: identity,
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>().having(
          (error) => error.reason,
          'reason',
          ChatHistoryAttachmentFailure.tooLarge,
        ),
      ),
    );
  });

  test('checks account identity after every text read chunk', () async {
    final document = File('${tempDir.path}/account.txt');
    await document.writeAsString('safe');
    attachments[1] = [
      _attachment(messageId: 1, file: document, name: 'account.txt'),
    ];
    final capturedIdentity = identity;
    final guardedBuilder = ChatMessageHistoryBuilder(
      loadAttachments: (messageId) async => attachments[messageId] ?? const [],
      currentIdentity: () => identity,
      isPartitionReady: () => true,
      readFileChunks: (file, maxBytes) async* {
        yield 'first'.codeUnits;
        identity = LocalDataIdentity.authenticated('new-account');
        yield 'second'.codeUnits;
      },
    );

    await expectLater(
      guardedBuilder.build(
        messages: [_message(1, tables.MessageRole.user, 'Private question')],
        model: testModelGpt4o,
        expectedIdentity: capturedIdentity,
      ),
      throwsA(isA<LocalDataWorkAdmissionException>()),
    );
  });

  test('a broken historical DOCX is a visible typed failure', () async {
    final document = File('${tempDir.path}/broken.docx');
    await document.writeAsString('not a ZIP package');
    attachments[1] = [
      _attachment(messageId: 1, file: document, name: 'broken.docx'),
    ];

    await expectLater(
      builder().build(
        messages: [_message(1, tables.MessageRole.user, 'Read this.')],
        model: testModelGpt4o,
        expectedIdentity: identity,
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>().having(
          (error) => error.reason,
          'reason',
          ChatHistoryAttachmentFailure.extractionFailed,
        ),
      ),
    );
  });

  test(
    'account swap during attachment loading rejects old-account work',
    () async {
      final capturedIdentity = identity;
      final swappingBuilder = ChatMessageHistoryBuilder(
        loadAttachments: (messageId) async {
          identity = LocalDataIdentity.authenticated('new-account');
          return const [];
        },
        currentIdentity: () => identity,
        isPartitionReady: () => true,
      );

      await expectLater(
        swappingBuilder.build(
          messages: [_message(1, tables.MessageRole.user, 'Private question')],
          model: testModelGpt4o,
          expectedIdentity: capturedIdentity,
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
    },
  );
}

Message _message(
  int id,
  tables.MessageRole role,
  String content, {
  String? toolCalls,
  String? toolCallId,
  tables.MessageStatus status = tables.MessageStatus.sent,
  String? requestMetadata,
}) {
  return Message(
    id: id,
    conversationId: 1,
    content: content,
    role: role,
    status: status,
    requestMetadata: requestMetadata,
    createdAt: DateTime.fromMillisecondsSinceEpoch(id),
    webSearchUsed: false,
    toolCalls: toolCalls,
    toolCallId: toolCallId,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

Attachment _attachment({
  int? id,
  required int messageId,
  required File file,
  required String name,
  tables.AttachmentType type = tables.AttachmentType.document,
  String mimeType = 'text/plain',
}) {
  return Attachment(
    id: id ?? messageId,
    messageId: messageId,
    filePath: file.path,
    fileName: name,
    type: type,
    fileSize: file.existsSync() ? file.lengthSync() : 1,
    mimeType: mimeType,
  );
}
