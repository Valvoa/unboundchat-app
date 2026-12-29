// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pdfrx/pdfrx.dart' as pdfrx;
import 'package:flutter/services.dart';
import 'package:unboundchat/services/chat/chat_message_history_builder.dart';
import 'package:unboundchat/services/chat/provider_message_converter.dart';
import '../../../helpers/test_models.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart'
    show AgentRunStatus, ConversationKind, MessageRole;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/chat/domain/message_sentinels.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';
import 'package:unboundchat/services/export/export_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';
import '../../../helpers/mock_services.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'default share adapter supplies an in-view iPad popover rectangle',
    () async {
      const channel = MethodChannel('dev.fluttercommunity.plus/share');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls++;
        final args = call.arguments as Map;
        expect(args['originWidth'], greaterThan(0));
        expect(args['originHeight'], greaterThan(0));
        final view =
            TestWidgetsFlutterBinding.instance.platformDispatcher.implicitView!;
        final size = view.physicalSize / view.devicePixelRatio;
        expect(args['originX'], greaterThanOrEqualTo(0));
        expect(args['originY'], greaterThanOrEqualTo(0));
        expect(
          (args['originX'] as num) + (args['originWidth'] as num),
          lessThanOrEqualTo(size.width),
        );
        expect(
          (args['originY'] as num) + (args['originHeight'] as num),
          lessThanOrEqualTo(size.height),
        );
        return 'shared';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await container
          .read(exportPlatformAdapterProvider)
          .shareFile(file: File('build/unused.txt'), subject: 'export');
      expect(calls, 1);
    },
  );

  group('ExportService', () {
    late AppDatabase db;
    late ProviderContainer container;

    setUp(() {
      db = createTestDatabase();
      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncQueueManagerProvider.overrideWithValue(MockSyncQueueManager()),
          syncServiceProvider.overrideWithValue(MockSyncService()),
          syncAuthProvider.overrideWithValue(MockSyncAuthService()),
        ],
      );
    });

    tearDown(() async {
      container.dispose();
      await db.close();
    });

    // Since ExportService methods are private, we test via the
    // data flow: insert data → export → verify output format.
    // However, ExportService requires a Ref to read the message
    // repository, so we test the format logic indirectly.
    //
    // For a more direct test, we test the output format by
    // creating a container with real repos and calling
    // exportConversation.

    group('via container', () {
      late ExportService service;

      setUp(() {
        // Create the service through the container so it has
        // access to messageRepositoryProvider
        service = container.read(exportServiceProvider);
      });

      test('human and JSON exports never include local UI drafts', () async {
        final conv = await insertTestConversation(db);
        final msg = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Visible answer',
        );
        await (db.update(db.messages)..where((t) => t.id.equals(msg.id))).write(
          const MessagesCompanion(uiBlockState: Value('PRIVATE-DRAFT')),
        );
        for (final format in [
          ExportFormat.json,
          ExportFormat.markdown,
          ExportFormat.plainText,
        ]) {
          for (final text in [
            await service.exportConversation(conv, format),
            await service.exportAllConversations(format),
          ]) {
            expect(text, contains('Visible answer'));
            expect(text, isNot(contains('PRIVATE-DRAFT')));
            expect(text, isNot(contains('uiBlockState')));
          }
        }
      });

      const visual =
          '```ui\n{"type":"stats","items":[{"label":"Count","value":"12"}]}\n```';
      test(
        'human exports convert assistant visuals; JSON and model history retain source',
        () async {
          final conv = await insertTestConversation(db, title: 'Visual export');
          final assistant = await insertTestMessage(
            db,
            conversationId: conv.id,
            role: MessageRole.assistant,
            content: visual,
          );
          for (final format in [
            ExportFormat.markdown,
            ExportFormat.plainText,
          ]) {
            for (final result in [
              await service.exportConversation(conv, format),
              await service.exportAllConversations(format),
            ]) {
              expect(result, contains('Count: 12'));
              expect(result, isNot(contains('```ui')));
              expect(result, isNot(contains('"type"')));
            }
          }
          final raw =
              jsonDecode(
                    await service.exportConversation(conv, ExportFormat.json),
                  )
                  as Map;
          expect((raw['messages'] as List).single['content'], visual);
          const identity = LocalDataIdentity.guest();
          final history =
              await ChatMessageHistoryBuilder(
                loadAttachments: (_) async => [],
                currentIdentity: () => identity,
                isPartitionReady: () => true,
              ).build(
                messages: [assistant],
                model: testModelGpt4o,
                expectedIdentity: identity,
              );
          expect(history.single.content, visual);
          expect(
            ProviderMessageConverter.toOpenAI(history).single.content,
            visual,
          );
          expect(
            ProviderMessageConverter.toSelfHosted(history).single['content'],
            visual,
          );
          await insertTestMessage(db, conversationId: conv.id, content: visual);
          for (final format in [
            ExportFormat.markdown,
            ExportFormat.plainText,
          ]) {
            expect(
              await service.exportConversation(conv, format),
              contains(visual),
            );
          }
        },
      );

      test('both PDF paths contain readable visual text', () async {
        final platform = _PdfPlatform();
        final pdfContainer = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            syncQueueManagerProvider.overrideWithValue(MockSyncQueueManager()),
            syncServiceProvider.overrideWithValue(MockSyncService()),
            syncAuthProvider.overrideWithValue(MockSyncAuthService()),
            exportPlatformAdapterProvider.overrideWithValue(platform),
          ],
        );
        addTearDown(pdfContainer.dispose);
        final pdfService = pdfContainer.read(exportServiceProvider);
        final conv = await insertTestConversation(db, title: 'Visual export');
        final message = await insertTestMessage(
          db,
          conversationId: conv.id,
          role: MessageRole.assistant,
          content: visual,
        );
        await (db.update(
          db.messages,
        )..where((t) => t.id.equals(message.id))).write(
          const MessagesCompanion(uiBlockState: Value('PRIVATE-DRAFT')),
        );
        final single = await pdfService.exportConversationToPdf(conv);
        await pdfService.shareAllConversations(ExportFormat.pdf);
        for (final bytes in [single, platform.bytes!]) {
          // Read back by PDFium, as a reader would see it: the text is set in
          // embedded fonts, so the raw streams hold glyph ids, not words.
          final text = await _pdfText(bytes);
          expect(text, isNot(contains('PRIVATE-DRAFT')));
          expect(text, isNot(contains('uiBlockState')));
          expect(text, contains('Count: 12'));
          expect(text, isNot(contains('```ui')));
          expect(text, isNot(contains('"type"')));
        }
      });

      test('PDF exports use the bundled fonts, offline, for every script '
          'the app ships', () async {
        // The retired `PdfGoogleFonts` fetched Roboto over the network on
        // every export and fell back to Latin-only Helvetica offline,
        // dropping these characters. Any HTTP attempt is recorded and fails.
        final network = <Uri>[];
        final platform = _PdfPlatform();
        final pdfContainer = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            syncQueueManagerProvider.overrideWithValue(MockSyncQueueManager()),
            syncServiceProvider.overrideWithValue(MockSyncService()),
            syncAuthProvider.overrideWithValue(MockSyncAuthService()),
            exportPlatformAdapterProvider.overrideWithValue(platform),
          ],
        );
        addTearDown(pdfContainer.dispose);
        final pdfService = pdfContainer.read(exportServiceProvider);
        const words = 'Привет мир Ελληνικά Ünïcödé';
        final conv = await insertTestConversation(db, title: 'Шрифты');
        await insertTestMessage(
          db,
          conversationId: conv.id,
          role: MessageRole.assistant,
          content: words,
        );

        final exports = await HttpOverrides.runZoned(() async {
          final single = await pdfService.exportConversationToPdf(conv);
          await pdfService.shareAllConversations(ExportFormat.pdf);
          return [single, platform.bytes!];
        }, createHttpClient: (_) => _NoNetwork(network));

        expect(network, isEmpty);
        for (final bytes in exports) {
          final text = await _pdfText(bytes);
          expect(text, contains('Шрифты'));
          expect(text, contains(words));
        }
      });

      test('JSON export produces valid JSON', () async {
        final conv = await insertTestConversation(db, title: 'JSON Test');
        await insertTestMessage(db, conversationId: conv.id, content: 'Hello');
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Hi there',
          role: MessageRole.assistant,
        );

        final result = await service.exportConversation(
          conv,
          ExportFormat.json,
        );

        // Should be valid JSON
        final parsed = json.decode(result) as Map;
        expect(parsed['conversation'], isNotNull);
        expect(parsed['messages'], isList);
        expect((parsed['messages'] as List).length, 2);
      });

      test('Markdown export formats correctly', () async {
        final conv = await insertTestConversation(
          db,
          title: 'MD Test',
          modelId: 'openai/gpt-4o',
        );
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Question',
        );
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Answer',
          role: MessageRole.assistant,
        );

        final result = await service.exportConversation(
          conv,
          ExportFormat.markdown,
        );

        expect(result, contains('## MD Test'));
        expect(result, contains('### User'));
        expect(result, contains('### Assistant'));
        expect(result, contains('Question'));
        expect(result, contains('Answer'));
      });

      test('Plain text export includes all messages', () async {
        final conv = await insertTestConversation(db, title: 'Text Test');
        await insertTestMessage(db, conversationId: conv.id, content: 'Hello');
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'World',
          role: MessageRole.assistant,
        );

        final result = await service.exportConversation(
          conv,
          ExportFormat.plainText,
        );

        expect(result, contains('TEXT TEST'));
        expect(result, contains('[USER]'));
        expect(result, contains('[ASSISTANT]'));
        expect(result, contains('Hello'));
        expect(result, contains('World'));
      });

      test('export handles empty conversation', () async {
        final conv = await insertTestConversation(db, title: 'Empty');

        final result = await service.exportConversation(
          conv,
          ExportFormat.json,
        );

        final parsed = json.decode(result) as Map;
        expect((parsed['messages'] as List), isEmpty);
      });

      test('substitutes agent run results for empty assistant rows', () async {
        final conv = await insertTestConversation(db, title: 'Agent Test');
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Do the thing',
        );
        final runRepo = AgentRunRepository(db);
        final run = await runRepo.createRun(
          query: 'Do the thing',
          title: 'Agent run',
          conversationId: conv.id,
        );
        await runRepo.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.completed,
          resultMarkdown: 'Here is the agent answer.',
        );
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: MessageRole.assistant,
          requestMetadata: json.encode({'agentRunSyncId': run.syncId}),
        );

        final markdown = await service.exportConversation(
          conv,
          ExportFormat.markdown,
        );
        expect(markdown, contains('Here is the agent answer.'));

        final jsonResult = await service.exportConversation(
          conv,
          ExportFormat.json,
        );
        final parsed = json.decode(jsonResult) as Map;
        final messages = parsed['messages'] as List;
        expect((messages.last as Map)['content'], 'Here is the agent answer.');
      });

      test('replaces attachment sentinel and tolerates missing runs', () async {
        final conv = await insertTestConversation(db, title: 'Sentinel Test');
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: agentAttachmentOnlyMessageSentinel,
        );
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: MessageRole.assistant,
          requestMetadata: json.encode({'agentRunSyncId': 'missing-run'}),
        );

        final result = await service.exportConversation(
          conv,
          ExportFormat.plainText,
        );

        expect(result, isNot(contains(agentAttachmentOnlyMessageSentinel)));
        expect(result, contains('[attachments]'));
        expect(result, contains('[agent response unavailable on this device]'));
      });

      test('bulk export never sweeps in a Hermes conversation', () async {
        final local = await insertTestConversation(db, title: 'Local chat');
        await insertTestMessage(
          db,
          conversationId: local.id,
          content: 'local body',
        );
        final seeded = await insertTestConversation(db, title: 'Hermes chat');
        await (db.update(
          db.conversations,
        )..where((row) => row.id.equals(seeded.id))).write(
          const ConversationsCompanion(
            kind: Value(ConversationKind.hermesRelay),
          ),
        );
        await insertTestMessage(
          db,
          conversationId: seeded.id,
          content: 'relay body',
        );

        final jsonResult = await service.exportAllConversations(
          ExportFormat.json,
        );
        final parsed = json.decode(jsonResult) as Map;
        expect(parsed['conversationCount'], 1);
        expect(jsonResult, contains('Local chat'));
        expect(jsonResult, isNot(contains('Hermes chat')));
        expect(jsonResult, isNot(contains('relay body')));

        final markdown = await service.exportAllConversations(
          ExportFormat.markdown,
        );
        expect(markdown, contains('## Local chat'));
        expect(markdown, isNot(contains('Hermes chat')));
        expect(markdown, isNot(contains('relay body')));
      });

      test('JSON export includes model metadata', () async {
        final conv = await insertTestConversation(
          db,
          title: 'Meta Test',
          modelId: 'anthropic/claude',
        );
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'test',
          modelId: 'anthropic/claude',
        );

        final result = await service.exportConversation(
          conv,
          ExportFormat.json,
        );

        final parsed = json.decode(result) as Map;
        final convData = parsed['conversation'] as Map<String, dynamic>;
        expect(convData['modelId'], 'anthropic/claude');
      });
    });

    group('account partition binding', () {
      late LocalDataIdentity identityA;
      late LocalDataIdentity identityB;
      late MockConversationRepository conversationsA;
      late MockConversationRepository conversationsB;
      late MockMessageRepository messagesA;
      late MockMessageRepository messagesB;
      late _MockEngagementAnalyticsService analytics;
      late _TestExportPlatformAdapter platform;

      setUp(() async {
        container.dispose();
        identityA = LocalDataIdentity.authenticated('account-a');
        identityB = LocalDataIdentity.authenticated('account-b');
        conversationsA = MockConversationRepository();
        conversationsB = MockConversationRepository();
        messagesA = MockMessageRepository();
        messagesB = MockMessageRepository();
        analytics = _MockEngagementAnalyticsService();
        platform = _TestExportPlatformAdapter(
          await Directory('build').createTemp('export_partition_test_'),
        );
        when(() => analytics.recordFeature(any())).thenAnswer((_) async {});

        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            conversationRepositoryProvider.overrideWith((ref) {
              return ref.watch(localDataIdentityProvider) == identityA
                  ? conversationsA
                  : conversationsB;
            }),
            messageRepositoryProvider.overrideWith((ref) {
              return ref.watch(localDataIdentityProvider) == identityA
                  ? messagesA
                  : messagesB;
            }),
            engagementAnalyticsServiceProvider.overrideWithValue(analytics),
            exportPlatformAdapterProvider.overrideWithValue(platform),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identityA);
      });

      tearDown(() async {
        if (await platform.directory.exists()) {
          await platform.directory.delete(recursive: true);
        }
      });

      test(
        'delayed A export never reads B rows or publishes mixed output',
        () async {
          final conversationA = await insertTestConversation(
            db,
            title: 'Account A',
          );
          final messageA = await insertTestMessage(
            db,
            conversationId: conversationA.id,
            content: 'A-only row',
          );
          final conversationB = await insertTestConversation(
            db,
            title: 'Account B',
          );
          final messageB = await insertTestMessage(
            db,
            conversationId: conversationB.id,
            content: 'B-only row',
          );
          final readStarted = Completer<void>();
          final releaseRead = Completer<List<Message>>();

          when(
            () => conversationsA.getAllConversations(),
          ).thenAnswer((_) async => [conversationA]);
          when(() => messagesA.getMessages(conversationA.id)).thenAnswer((
            _,
          ) async {
            readStarted.complete();
            return releaseRead.future;
          });
          when(
            () => conversationsB.getAllConversations(),
          ).thenAnswer((_) async => [conversationB]);
          when(
            () => messagesB.getMessages(conversationB.id),
          ).thenAnswer((_) async => [messageB]);

          final service = container.read(exportServiceProvider);
          final operation = service.shareAllConversations(ExportFormat.json);
          await readStarted.future;
          var barrierReleased = false;
          final barrierWait = container
              .read(localDataExportOperationBarrierProvider)
              .waitForIdle()
              .then((_) => barrierReleased = true);
          await Future<void>.delayed(Duration.zero);
          expect(barrierReleased, isFalse);

          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(identityB);
          releaseRead.complete([messageA]);

          await expectLater(
            operation,
            throwsA(isA<StaleExportOperationException>()),
          );
          await barrierWait;
          expect(barrierReleased, isTrue);
          verify(() => conversationsA.getAllConversations()).called(1);
          verify(() => messagesA.getMessages(conversationA.id)).called(1);
          verifyNever(() => conversationsB.getAllConversations());
          verifyNever(() => messagesB.getMessages(any()));
          expect(platform.shareCalls, 0);
          expect(platform.sharedContents, isNull);
          expect(await platform.directory.list().toList(), isEmpty);
        },
      );

      test('stale staged output is removed before share', () async {
        final conversation = await insertTestConversation(
          db,
          title: 'Stale output',
        );
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'A' * (110 * 1024),
        );
        when(
          () => messagesA.getMessages(conversation.id),
        ).thenAnswer((_) async => [message]);

        final service = container.read(exportServiceProvider);
        final operation = service.shareConversation(
          conversation,
          ExportFormat.json,
        );
        await _waitForStagedFile(platform.directory);

        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identityB);

        await expectLater(
          operation,
          throwsA(isA<StaleExportOperationException>()),
        );
        expect(platform.shareCalls, 0);
        expect(await platform.directory.list().toList(), isEmpty);
      });

      test(
        'same-title publications retain separate bytes and cleanup ownership',
        () async {
          final service = container.read(exportServiceProvider);
          Future<void> share(String content) => service.shareTextDocument(
            content: content,
            format: ExportFormat.plainText,
            fileNameSeed: 'same',
            subject: 'same',
          );
          final cleanups = <void Function()>[];
          final timerZone = ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              if (duration == const Duration(minutes: 5)) {
                cleanups.add(callback);
              }
              return parent.createTimer(zone, duration, callback);
            },
          );
          await runZoned(() => share('first'), zoneSpecification: timerZone);
          final first = platform.sharedFile!;
          await runZoned(() => share('second'), zoneSpecification: timerZone);
          final second = platform.sharedFile!;
          expect(first.path, isNot(second.path));
          expect(first.uri.pathSegments.last, 'same.txt');
          expect(second.uri.pathSegments.last, 'same.txt');
          expect(await first.readAsString(), 'first');
          expect(cleanups, hasLength(2));
          cleanups.first();
          for (
            var attempt = 0;
            attempt < 100 && await first.parent.exists();
            attempt++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(await first.parent.exists(), false);
          expect(await second.readAsString(), 'second');
        },
      );

      test(
        'share cleanup failure logs a stable code without changing publication',
        () async {
          final logs = captureServiceFailureLogs();
          final staging = await platform.directory.createTemp(
            'cleanup-failure-',
          );
          final cache = _CleanupDirectory();
          final scratch = _CleanupDirectory();
          when(
            () => cache.createTemp('export-'),
          ).thenAnswer((_) async => scratch);
          when(() => scratch.path).thenReturn(staging.path);
          when(() => scratch.exists()).thenAnswer((_) async => true);
          when(
            () => scratch.delete(recursive: true),
          ).thenThrow(const FileSystemException('cleanup refused'));
          platform.cacheOverride = cache;
          void Function()? cleanup;
          final result = await runZoned(
            () => container
                .read(exportServiceProvider)
                .shareTextDocument(
                  content: 'export',
                  format: ExportFormat.plainText,
                  fileNameSeed: 'same',
                  subject: 'export',
                ),
            zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, duration, callback) {
                if (duration == const Duration(minutes: 5)) cleanup = callback;
                return parent.createTimer(zone, duration, callback);
              },
            ),
          );
          expect(result, isNull);
          expect(platform.shareCalls, 1);
          cleanup!();
          for (
            var attempt = 0;
            attempt < 100 &&
                !logs.join().contains('storage.export_temp_cleanup.degraded');
            attempt++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(logs.join(), contains('storage.export_temp_cleanup.degraded'));
          expect(
            logs.join(),
            contains('errorCode=file_save_staging_outcome_unknown'),
          );
        },
      );

      test('same-identity export publishes its captured rows', () async {
        final conversation = await insertTestConversation(
          db,
          title: 'Stable account',
        );
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'same-identity row',
        );
        when(
          () => messagesA.getMessages(conversation.id),
        ).thenAnswer((_) async => [message]);

        final service = container.read(exportServiceProvider);
        final result = await service.shareConversation(
          conversation,
          ExportFormat.json,
        );

        expect(result, isNull);
        expect(platform.shareCalls, 1);
        expect(platform.sharedContents, contains('same-identity row'));
      });

      test(
        'shareTextDocument publishes text and refuses JSON or PDF',
        () async {
          final service = container.read(exportServiceProvider);

          final result = await service.shareTextDocument(
            content: '## Helper\n\nalready rendered\n',
            format: ExportFormat.markdown,
            fileNameSeed: 'Helper Channel',
            subject: 'Helper Channel',
          );

          expect(result, isNull);
          expect(platform.shareCalls, 1);
          expect(platform.sharedFileName, 'helper_channel.md');
          expect(platform.sharedContents, contains('already rendered'));
          verifyNever(() => conversationsA.getAllConversations());
          verifyNever(() => messagesA.getMessages(any()));

          for (final format in [ExportFormat.json, ExportFormat.pdf]) {
            await expectLater(
              service.shareTextDocument(
                content: 'anything',
                format: format,
                fileNameSeed: 'Helper Channel',
                subject: 'Helper Channel',
              ),
              throwsA(isA<UnsupportedError>()),
            );
          }
          expect(platform.shareCalls, 1);
        },
      );

      test(
        'filename sanitization uses the shortened sanitized length',
        () async {
          final conversation = await insertTestConversation(
            db,
            title: 'Double  space<>',
          );
          when(
            () => messagesA.getMessages(conversation.id),
          ).thenAnswer((_) async => const []);

          final service = container.read(exportServiceProvider);
          await service.shareConversation(conversation, ExportFormat.json);

          expect(platform.shareCalls, 1);
          expect(platform.sharedFileName, 'double_space__.json');
        },
      );
    });
  });
}

final class _MockEngagementAnalyticsService extends Mock
    implements EngagementAnalyticsService {
  @override
  Future<void> recordFirstToken({
    required String route,
    required String provider,
    required Duration elapsed,
    required int promptTokens,
    required int toolCalls,
  }) async {}

  @override
  void recordOnboardingChoice(String choice) {}
}

final class _TestExportPlatformAdapter implements ExportPlatformAdapter {
  _TestExportPlatformAdapter(this.directory);

  final Directory directory;
  Directory? cacheOverride;
  int shareCalls = 0;
  File? sharedFile;
  String? sharedContents;
  String? sharedFileName;

  @override
  bool get usesSaveDialog => false;

  @override
  Future<Directory> cacheDirectory(LocalDataIdentity identity) async =>
      cacheOverride ?? directory;

  @override
  Future<String?> saveFile({
    required Uint8List bytes,
    required String fileName,
    required String extension,
  }) {
    throw UnsupportedError('Mobile test adapter does not save via dialog');
  }

  @override
  Future<void> shareFile({required File file, required String subject}) async {
    sharedFile = file;
    shareCalls++;
    sharedFileName = file.uri.pathSegments.last;
    sharedContents = await file.readAsString();
  }
}

Future<void> _waitForStagedFile(Directory directory) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (await directory.list().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      continue;
    }
    return;
  }
  fail('Export did not stage output before the timeout');
}

/// Records every HTTP request and refuses it.
class _NoNetwork implements HttpClient {
  _NoNetwork(this.requests);

  final List<Uri> requests;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    requests.add(url);
    throw const SocketException('The export test is offline');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #close || invocation.isSetter) return null;
    throw const SocketException('The export test is offline');
  }
}

class _PdfPlatform extends Mock implements ExportPlatformAdapter {
  Uint8List? bytes;
  @override
  bool get usesSaveDialog => true;
  @override
  Future<String?> saveFile({
    required Uint8List bytes,
    required String fileName,
    required String extension,
  }) async {
    this.bytes = bytes;
    return null;
  }
}

/// Every page's text as PDFium extracts it.
Future<String> _pdfText(List<int> bytes) async {
  final document = await pdfrx.PdfDocument.openData(
    Uint8List.fromList(bytes),
    sourceName: 'export-test',
  );
  try {
    final text = StringBuffer();
    for (final page in document.pages) {
      text.writeln((await page.loadText())?.fullText ?? '');
    }
    return text.toString();
  } finally {
    await document.dispose();
  }
}

class _CleanupDirectory extends Mock implements Directory {}
